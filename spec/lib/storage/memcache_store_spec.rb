# frozen_string_literal: true

describe Rack::MiniProfiler::MemcacheStore do
  context "page struct" do
    before do
      @store = Rack::MiniProfiler::MemcacheStore.new
      unless @store.alive?
        fail "Memcached does not appear to be running on localhost:11211. Use your favorite package manager to install and run it, use Docker with: `docker run -it --rm memcached`"
      end
    end

    describe "storage" do
      it "can store a PageStruct and retrieve it" do
        page_struct = Rack::MiniProfiler::TimerStruct::Page.new({})
        page_struct[:id] = "XYZ"
        page_struct[:random] = "random"
        @store.save(page_struct)
        page_struct = @store.load("XYZ")
        expect(page_struct[:random]).to eq("random")
        expect(page_struct[:id]).to eq("XYZ")
      end

      it "can list unviewed items for a user" do
        @store.set_unviewed("a", "XYZ")
        @store.set_unviewed("a", "ABC")
        expect(@store.get_unviewed_ids("a").length).to eq(2)
        expect(@store.get_unviewed_ids("a").include?("XYZ")).to be(true)
        expect(@store.get_unviewed_ids("a").include?("ABC")).to be(true)
      end

      it "can set all unviewed items for a user" do
        @store.set_unviewed("a", "XYZ")
        @store.set_unviewed("a", "ABC")
        @store.set_all_unviewed("a", %w[111 222])
        expect(@store.get_unviewed_ids("a")).to eq(%w[111 222])
        @store.set_all_unviewed("a", [])
      end

      it "can set an item to viewed once it is unviewed" do
        @store.set_unviewed("a", "XYZ")
        @store.set_unviewed("a", "ABC")
        @store.set_viewed("a", "XYZ")
        expect(@store.get_unviewed_ids("a")).to eq(["ABC"])
      end

      it "ignores entries flagged as serialized by a default Dalli client" do
        prefix = @store.instance_variable_get(:@prefix)
        default_client = Dalli::Client.new
        default_client.set("#{prefix}flagged", { "id" => "flagged" })

        expect(@store.load("flagged")).to be_nil
      end
    end
  end

  describe "allowed_tokens" do
    before { @store = Rack::MiniProfiler::MemcacheStore.new }

    it "returns tokens" do
      base_time = 1_700_000_000.0
      allow(@store).to receive(:wall_time).and_return(base_time)

      @store.flush_tokens

      tokens = @store.allowed_tokens
      expect(tokens.length).to eq(1)
      expect(tokens).to eq(@store.allowed_tokens)

      allow(@store).to receive(:wall_time).and_return(base_time + 1)
      new_tokens = @store.allowed_tokens
      expect(new_tokens.length).to eq(1)
      expect(new_tokens).to eq(tokens)

      # Minor backward clock skew within slack does not force a rotation
      allow(@store).to receive(:wall_time).and_return(base_time - 60)
      expect(@store.allowed_tokens).to eq(tokens)

      allow(@store).to receive(:wall_time).and_return(
        base_time + Rack::MiniProfiler::AbstractStore::MAX_TOKEN_AGE + 1,
      )
      new_tokens = @store.allowed_tokens
      expect(new_tokens.length).to eq(2)
      expect((new_tokens - tokens).length).to eq(1)
    end

    it "does not depend on CLOCK_MONOTONIC across hosts or reboots" do
      base_time = 1_700_000_000.0
      allow(@store).to receive(:wall_time).and_return(base_time)

      @store.flush_tokens
      tokens = nil
      clock_travel(100_000.0) { tokens = @store.allowed_tokens }

      clock_travel(1.0) { expect(@store.allowed_tokens).to eq(tokens) }

      clock_travel(100_000_000.0) { expect(@store.allowed_tokens).to eq(tokens) }
    end

    it "smoothly rotates legacy monotonic, far-future, or malformed token records" do
      base_time = 1_700_000_000.0
      allow(@store).to receive(:wall_time).and_return(base_time)

      client = @store.instance_variable_get(:@client)
      prefix = @store.instance_variable_get(:@prefix)

      legacy_token = SecureRandom.hex
      client.set("#{prefix}-tokens", JSON.generate([legacy_token, nil, 500_000.0]), nil, raw: true)
      tokens = @store.allowed_tokens
      expect(tokens.length).to eq(2)
      expect(tokens[1]).to eq(legacy_token)

      far_future_token = SecureRandom.hex
      far_future_time = base_time + Rack::MiniProfiler::AbstractStore::MAX_TOKEN_AGE * 10
      client.set(
        "#{prefix}-tokens",
        JSON.generate([far_future_token, nil, far_future_time]),
        nil,
        raw: true,
      )
      tokens = @store.allowed_tokens
      expect(tokens.length).to eq(2)
      expect(tokens[1]).to eq(far_future_token)

      [nil, "invalid", {}, []].each do |bad_cycle_at|
        token = SecureRandom.hex
        client.set("#{prefix}-tokens", JSON.generate([token, nil, bad_cycle_at]), nil, raw: true)
        tokens = @store.allowed_tokens
        expect(tokens.length).to eq(2)
        expect(tokens[1]).to eq(token)
      end

      # Non-array payload (even a 32-char string) must not be promoted to key2
      stray_string = SecureRandom.hex
      client.set("#{prefix}-tokens", JSON.generate(stray_string), nil, raw: true)
      tokens = @store.allowed_tokens
      expect(tokens.length).to eq(1)
      expect(tokens).not_to include(stray_string)

      client.set("#{prefix}-tokens", "not valid JSON", nil, raw: true)
      tokens = @store.allowed_tokens
      expect(tokens.length).to eq(1)
    end
  end

  context "passing in a Memcache client" do
    describe "client" do
      it "uses the passed in object rather than creating a new one" do
        require "dalli"

        client = instance_double("memcache-client")
        store = Rack::MiniProfiler::MemcacheStore.new(client: client)

        expect(client).to receive(:get)
        expect(Dalli::Client).not_to receive(:new)
        store.load("XYZ")
      end

      it "rejects a real Dalli::Client without RawSerializer" do
        require "dalli"

        expect { Rack::MiniProfiler::MemcacheStore.new(client: Dalli::Client.new) }.to raise_error(
          ArgumentError,
          /RawSerializer/,
        )
      end

      it "accepts a real Dalli::Client configured with RawSerializer" do
        require "dalli"

        client =
          Dalli::Client.new(
            nil,
            serializer: Rack::MiniProfiler::MemcacheStore::RawSerializer,
            compress: false,
          )
        store = Rack::MiniProfiler::MemcacheStore.new(client: client)
        expect(store.alive?).to be(true)
      end
    end
  end
end
