# frozen_string_literal: true

require "rack"

describe Rack::MiniProfiler do
  let(:store) { described_class::MemoryStore.new }
  let(:app) { ->(_env) { [200, { Rack::CONTENT_TYPE => "text/html" }, [+"<body>ok</body>"]] } }
  let(:profiler) { described_class.new(app, storage_instance: store) }

  before do
    described_class.reset_config
    described_class.config.storage_failure = ->(error) { raise error }
  end

  after do
    described_class.current = nil
    described_class.reset_config
  end

  describe "#matches_action?" do
    it "returns false without matching when query string is absent or empty" do
      expect(profiler.matches_action?("skip", {})).to be(false)
      expect(profiler.matches_action?("skip", { "QUERY_STRING" => "" })).to be(false)
      expect(profiler.matches_action?("skip", { "QUERY_STRING" => "page=2&sort=asc" })).to be(false)
      expect(profiler.matches_action?("skip", { "QUERY_STRING" => "apple=1" })).to be(false)
    end

    it "matches the configured profile_parameter in query string and the request header" do
      expect(profiler.matches_action?("skip", { "QUERY_STRING" => "a=1&pp=skip&b=2" })).to be(true)
      expect(
        profiler.matches_action?("flamegraph", { "QUERY_STRING" => "pp=async-flamegraph" }),
      ).to(be(false))
      expect(profiler.matches_action?("skip", { "HTTP_X_RACK_MINI_PROFILER" => "skip" })).to be(
        true,
      )

      described_class.config.profile_parameter = "profile"
      expect(profiler.matches_action?("help", { "QUERY_STRING" => "pp=help" })).to be(false)
      expect(profiler.matches_action?("help", { "QUERY_STRING" => "profile=help" })).to be(true)
    end

    it "handles invalid UTF-8 bytes in QUERY_STRING without raising" do
      env = { "QUERY_STRING" => "a=\xFF&pp=skip".dup }
      expect(profiler.matches_action?("skip", env)).to be(true)
      expect(profiler.matches_action?("help", env)).to be(false)
    end
  end

  describe "#inject_profiler and #inject" do
    it "computes unviewed IDs only once for both the response header and injected script" do
      expect(store).to receive(:get_unviewed_ids).once.and_call_original

      status, headers, body = profiler.call(Rack::MockRequest.env_for("/books"))
      expect(status).to eq(200)

      html = +""
      body.each { |chunk| html << chunk }
      expect(headers["x-miniprofiler-ids"]).not_to be_empty
      expect(html).to include(%(data-ids="#{headers["x-miniprofiler-ids"]}"))
    end

    it "handles closing tags at offset 0 of a chunk" do
      chunked_app = ->(_env) do
        [200, { Rack::CONTENT_TYPE => "text/html" }, [+"<body>hi", +"</body>"]]
      end
      chunked_profiler = described_class.new(chunked_app, storage_instance: store)

      _status, _headers, body = chunked_profiler.call(Rack::MockRequest.env_for("/books"))
      html = +""
      body.each { |chunk| html << chunk }
      expect(html).to match(%r{<body>hi<script .*</body>}m)
    end

    it "normalizes PATH_INFO only when // is present" do
      status, _headers, _body = profiler.call(Rack::MockRequest.env_for("//books"))
      expect(status).to eq(200)
    end

    it "keeps inject backwards compatible with and without an explicit index" do
      expect(profiler.inject(+"<body>hi</body>", +"<script/>")).to eq("<body>hi<script/></body>")
      expect(profiler.public_send(:inject, +"<body>hi</body>") { +"<script/>" }).to eq(
        "<body>hi<script/></body>",
      )
      expect(profiler.inject(+"</body>", +"<script/>", index: 0)).to eq("<script/></body>")
    end

    it "reuses precomputed ids in get_profile_script without recomputing" do
      env = Rack::MockRequest.env_for("/books")
      described_class.create_current(env)

      expect(profiler).not_to receive(:ids_comma_separated)
      expect(profiler.get_profile_script(env, {}, ids: "id1,id2")).to include('data-ids="id1,id2"')
      expect(profiler.get_profile_script(env, {}, ids: "")).to include('data-ids=""')
    end

    it "computes ids in get_profile_script when ids: is omitted" do
      env = Rack::MockRequest.env_for("/books")
      described_class.create_current(env)

      expect(profiler).to receive(:ids_comma_separated).with(env).once.and_return("computed")
      expect(profiler.get_profile_script(env)).to include('data-ids="computed"')
    end
  end
end
