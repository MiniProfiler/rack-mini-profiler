# frozen_string_literal: true

describe Rack::MiniProfiler::MemcacheStore do
  FakeMemcache =
    Class.new do
      attr_reader :data

      def initialize
        @data = {}
      end

      def alive!
        true
      end

      def get(key)
        @data[key]
      end

      def set(key, value, _ttl, raw:)
        validate_write(value, raw)
        @data[key] = value
        true
      end

      def add(key, value, _ttl, raw:)
        validate_write(value, raw)
        return false if @data.key?(key)

        @data[key] = value
        true
      end

      def cas(key, ttl, raw:)
        return if !@data.key?(key)

        set(key, yield(@data[key]), ttl, raw: raw)
      end

      def delete(key)
        @data.delete(key)
      end

      private

      def validate_write(value, raw)
        raise ArgumentError, "expected a raw String write" unless raw == true && String === value
      end
    end

  let(:client) { FakeMemcache.new }
  let(:store) { described_class.new(client: client) }
  let(:prefix) { store.instance_variable_get(:@prefix) }
  let(:token_key) { "#{prefix}-tokens" }
  let(:user_key) { "#{prefix}-alice-v" }

  it "accepts an injected client with no Dalli loaded" do
    hide_const("Dalli")
    expect(store).to be_alive
    expect(defined?(Dalli)).to be_nil

    allow(client).to receive(:alive!).and_raise(ArgumentError, "unrelated error")
    expect { store.alive? }.to raise_error(ArgumentError, "unrelated error")
  end

  describe "Dalli client configuration" do
    before do
      stub_const("Dalli", Module.new)
      dalli_client =
        Class.new(FakeMemcache) do
          def initialize(_servers, options)
            super()
            @options = options
          end
        end
      stub_const("Dalli::Client", dalli_client)
      stub_const("Dalli::RingError", Class.new(StandardError))
    end

    it "configures the default Dalli client for raw writes and safe reads" do
      expect(Dalli::Client).to receive(:new).with(
        nil,
        serializer: described_class::RawSerializer,
        compress: false,
      ).and_return(client)
      expect(described_class::RawSerializer.load("raw bytes")).to eq("raw bytes")

      allow(client).to receive(:alive!).and_raise(Dalli::RingError)
      expect(described_class.new).not_to be_alive
    end

    it "rejects implicit, nil, and unsafe serializers on injected Dalli clients" do
      unsafe_serializer =
        Module.new do
          def self.load(_bytes)
            raise "unsafe object deserialization"
          end
        end

      [{}, { serializer: nil }, { serializer: unsafe_serializer }].each do |options|
        unsafe_client = Dalli::Client.new(nil, options)
        expect { described_class.new(client: unsafe_client) }.to raise_error(
          ArgumentError,
          /serializer: .*RawSerializer or omit client:/,
        )
      end
    end

    it "accepts a Dalli client with the raw serializer and leaves custom adapters alone" do
      safe_client = Dalli::Client.new(nil, serializer: described_class::RawSerializer)
      expect(described_class.new(client: safe_client)).to be_alive
      expect(store).to be_alive
    end
  end

  it "stores and loads a page with a flamegraph and custom fields" do
    page = Rack::MiniProfiler::TimerStruct::Page.new({})
    page[:flamegraph] = { "samples" => 2 }
    page[:custom_fields] = { "field" => "value" }
    store.save(page)

    raw = client.get("#{prefix}#{page[:id]}")
    expect(JSON.parse(raw)).to include("id" => page[:id], "flamegraph" => page[:flamegraph])
    loaded = store.load(page[:id])
    expect(loaded[:custom_fields]).to eq(page[:custom_fields])
    expect(loaded[:flamegraph]).to eq(page[:flamegraph])
  end

  it "does not look up entries from the old cache namespace" do
    legacy_key = "MPMemcacheStore-#{Rack::MiniProfiler::VERSION}old-id"
    expect(client).not_to receive(:get).with(legacy_key)
    expect(store.load("old-id")).to be_nil
  end

  it "treats malformed and non-page data as a cache miss" do
    [nil, {}, "{", "[]", "{}"].each do |raw|
      client.data["#{prefix}bad"] = raw
      expect(store.load("bad")).to be_nil
    end
  end

  it "adds, removes, and replaces unviewed IDs using only JSON strings" do
    expect(store.get_unviewed_ids("alice")).to eq([])
    store.set_unviewed("alice", "id1")
    store.set_unviewed("alice", "id1")
    store.set_unviewed("alice", "id2")
    expect(store.get_unviewed_ids("alice")).to eq(%w[id1 id2])

    store.set_viewed("alice", "id1")
    expect(JSON.parse(client.get(user_key)).keys).to eq(["id2"])

    store.set_all_unviewed("alice", %w[id3 id4])
    expect(store.get_unviewed_ids("alice")).to eq(%w[id3 id4])
    store.set_all_unviewed("alice", [])
    expect(client.get(user_key)).to eq("{}")
  end

  it "re-creates the list with the new ID if the key is evicted during CAS" do
    client.data[user_key] = '["old-id"]'
    expect(client).to receive(:cas).with(
      user_key,
      described_class::EXPIRES_IN_SECONDS,
      raw: true,
    ) do
      client.data.delete(user_key)
      false
    end

    store.set_unviewed("alice", "new-id")
    expect(JSON.parse(client.get(user_key)).keys).to eq(["new-id"])
  end

  it "retries a CAS conflict without losing concurrently added IDs" do
    client.data[user_key] = '["old-id"]'
    attempts = 0
    expect(client).to receive(:cas).twice.and_wrap_original do |cas, key, ttl, **options, &update|
      attempts += 1
      if attempts == 1
        client.data[user_key] = '["old-id","concurrent-id"]'
        false
      else
        cas.call(key, ttl, **options, &update)
      end
    end

    store.set_unviewed("alice", "new-id")
    expect(store.get_unviewed_ids("alice")).to eq(%w[old-id concurrent-id new-id])
  end

  it "recovers malformed unviewed data in both reads and compare-and-set updates" do
    [["old-id"], "{", "{}", "null", '{"bad":"nope","nil":null}', "[\"\xFF\"]".b].each do |raw|
      client.data[user_key] = raw
      expect(store.get_unviewed_ids("alice")).to eq([])
      store.set_unviewed("alice", "new-id")
      expect(store.get_unviewed_ids("alice")).to eq(["new-id"])
    end
  end

  it "preserves individual expiry times when refreshing and truncating the list" do
    store = described_class.new(client: client, expires_in: 5)
    allow(store).to receive(:wall_time).and_return(100)
    store.set_unviewed("alice", "old")
    store.set_unviewed("alice", "dropped")

    allow(store).to receive(:wall_time).and_return(103)
    store.set_unviewed("alice", "fresh")
    store.set_all_unviewed("alice", %w[fresh old])
    expect(store.get_unviewed_ids("alice")).to eq(%w[fresh old])

    allow(store).to receive(:wall_time).and_return(105)
    expect(client).to receive(:get).with(user_key).once.and_call_original
    expect(store.get_unviewed_ids("alice")).to eq(["fresh"])
  end

  it "keeps unviewed IDs indefinitely when expires_in is 0" do
    store = described_class.new(client: client, expires_in: 0)
    store.set_unviewed("alice", "id1")
    allow(store).to receive(:wall_time).and_return(Time.now.to_f + 1_000_000)
    expect(store.get_unviewed_ids("alice")).to eq(["id1"])
  end

  it "stores token records as JSON, rotates valid old tokens, and deletes the record on flush" do
    base_time = 1_700_000_000.0
    timeout = Rack::MiniProfiler::AbstractStore::MAX_TOKEN_AGE
    allow(store).to receive(:wall_time).and_return(base_time)
    first_token = store.allowed_tokens.first
    expect(JSON.parse(client.get(token_key))).to eq([first_token, nil, base_time + timeout])
    expect(store.allowed_tokens).to eq([first_token])

    allow(store).to receive(:wall_time).and_return(base_time + timeout + 1)
    new_token, previous_token = store.allowed_tokens
    expect(new_token).not_to eq(first_token)
    expect(previous_token).to eq(first_token)

    store.flush_tokens
    expect(client.data).not_to have_key(token_key)
  end

  it "replaces corrupt and non-array token records" do
    token = "a" * 32
    [[token, nil, 0], "{", "{}", JSON.generate(token)].each do |raw|
      client.data[token_key] = raw
      tokens = store.allowed_tokens
      expect(tokens.size).to eq(1)
      expect(tokens).not_to include(token)
      expect(JSON.parse(client.get(token_key)).first).to eq(tokens.first)
    end
  end
end
