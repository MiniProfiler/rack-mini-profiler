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

    it "matches exact query-parameter boundaries without triggering on substrings" do
      expect(profiler.matches_action?("disable", { "QUERY_STRING" => "q=pp=disable" })).to be(false)
      expect(profiler.matches_action?("skip", { "QUERY_STRING" => "otherpp=skip" })).to be(false)
      expect(profiler.matches_action?("disable", { "QUERY_STRING" => "pp=disable-extra" })).to be(
        false,
      )
      expect(
        profiler.matches_action?("full-backtrace", { "QUERY_STRING" => "q=pp=full-backtrace" }),
      ).to be(false)
      expect(
        profiler.matches_action?("disable", { "QUERY_STRING" => "q=pp=disable&pp=disable" }),
      ).to be(true)

      described_class.config.profile_parameter = "é"
      expect(profiler.matches_action?("skip", { "QUERY_STRING" => "q=é=skip&é=skip" })).to be(true)
      expect(profiler.matches_action?("skip", { "QUERY_STRING" => "q=é=skip" })).to be(false)
    end

    it "handles invalid UTF-8 bytes in QUERY_STRING without raising" do
      env = { "QUERY_STRING" => "a=\xFF&pp=skip".dup }
      expect(profiler.matches_action?("skip", env)).to be(true)
      expect(profiler.matches_action?("help", env)).to be(false)
    end
  end

  describe "#call with invalid UTF-8 query strings" do
    it "serves normal requests without raising in live_report" do
      %W[a=\xFF a=\xFF&pp=agent pp=results&bad=\xFF].each do |bad_qs|
        env = Rack::MockRequest.env_for("/books").merge("QUERY_STRING" => bad_qs.dup)
        status, headers, _body = profiler.call(env)
        expect(status).to eq(200)
        expect(headers["x-miniprofiler-report"]).to be_nil
      end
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

    it "strips CDN and proxy cache headers case-insensitively when disable_caching is enabled" do
      # Use opposite casing from Rack::CACHE_CONTROL so the case-insensitive fallback is exercised on both Rack 2 and 3.
      cache_control_key = Rack::CACHE_CONTROL == "Cache-Control" ? "cache-control" : "Cache-Control"
      cdn_app = ->(_env) do
        headers = {
          Rack::CONTENT_TYPE => "text/html",
          cache_control_key => "public, max-age=300",
          "CDN-Cache-Control" => "max-age=600",
          "Cloudflare-CDN-Cache-Control" => "max-age=600",
          "Vercel-CDN-Cache-Control" => "max-age=3600",
          "Netlify-CDN-Cache-Control" => "max-age=3600",
          "Surrogate-Control" => "max-age=600",
          "Edge-Control" => "max-age=600",
          "X-Accel-Expires" => "600",
          "Expires" => "Wed, 21 Oct 2026 07:28:00 GMT",
          "Last-Modified" => "Wed, 21 Oct 2025 07:28:00 GMT",
          "Pragma" => "public",
          "Age" => "12",
          "ETag" => '"abc"',
          "Date" => "Wed, 21 Oct 2026 07:00:00 GMT",
          "Vary" => "Accept-Encoding",
        }
        [200, headers, [+"<body>ok</body>"]]
      end
      cdn_profiler = described_class.new(cdn_app, storage_instance: store)

      status, headers, _body = cdn_profiler.call(Rack::MockRequest.env_for("/books"))
      expect(status).to eq(200)
      expect(headers["x-miniprofiler-original-cache-control"]).to eq("public, max-age=300")
      expect(headers[Rack::CACHE_CONTROL]).to eq("no-store, must-revalidate, private, max-age=0")
      expect(headers.keys.count { |k| k.casecmp?("cache-control") }).to eq(1)
      expect(headers["Vary"]).to eq("Accept-Encoding")
      %w[
        CDN-Cache-Control
        Cloudflare-CDN-Cache-Control
        Vercel-CDN-Cache-Control
        Netlify-CDN-Cache-Control
        Surrogate-Control
        Edge-Control
        X-Accel-Expires
        Expires
        Last-Modified
        Pragma
        Age
        ETag
        Date
      ].each { |header| expect(headers.keys.map(&:downcase)).not_to include(header.downcase) }

      if defined?(Rack::Utils::HeaderHash)
        hh_app = ->(_env) do
          [
            200,
            Rack::Utils::HeaderHash.new(
              Rack::CONTENT_TYPE => "text/html",
              "Surrogate-Control" => "max-age=60",
            ),
            [+"<body>ok</body>"],
          ]
        end
        _, hh_headers, =
          described_class.new(hh_app, storage_instance: store).call(
            Rack::MockRequest.env_for("/books"),
          )
        expect(hh_headers.key?("Surrogate-Control")).to be(false)
        expect(hh_headers.key?("surrogate-control")).to be(false)
      end
    end

    it "leaves CDN and proxy cache headers intact when disable_caching is false" do
      described_class.config.disable_caching = false
      cdn_app = ->(_env) do
        [
          200,
          {
            Rack::CONTENT_TYPE => "text/html",
            Rack::CACHE_CONTROL => "public, max-age=300",
            "Surrogate-Control" => "max-age=600",
            "CDN-Cache-Control" => "max-age=600",
          },
          [+"<body>ok</body>"],
        ]
      end
      cdn_profiler = described_class.new(cdn_app, storage_instance: store)

      _status, headers, _body = cdn_profiler.call(Rack::MockRequest.env_for("/books"))
      expect(headers[Rack::CACHE_CONTROL]).to eq("public, max-age=300")
      expect(headers["Surrogate-Control"]).to eq("max-age=600")
      expect(headers["CDN-Cache-Control"]).to eq("max-age=600")
    end
  end
end
