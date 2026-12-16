# frozen_string_literal: true

require "rack/mock"

describe Rack::MiniProfiler, "#inject_profiler" do
  before do
    described_class.reset_config
    described_class.config.storage_failure = ->(error) { raise error }
  end

  after { described_class.reset_config }

  let(:html) { ['<base href="https://other.example/">', "<body></body>"] }
  let(:version) { described_class::ASSET_VERSION }

  def profile_response(env = {})
    profiler =
      described_class.new(
        lambda { |_env| [200, { Rack::CONTENT_TYPE => "text/html" }, html.map(&:dup)] },
      )
    Rack::MockRequest.new(profiler).get("https://app.example:8443/page", env)
  end

  def profile_script(env = {})
    profile_response(env).body.scan(/([a-z-]+)="([^"]*)"/).to_h
  end

  it "skips script injection on base-tag pages unless public_origin is configured" do
    warnings = []
    described_class.config.logger = double(warn: nil)
    allow(described_class.config.logger).to receive(:warn) { |msg| warnings << msg }

    response =
      profile_response(
        "REMOTE_ADDR" => "127.0.0.1",
        "HTTP_X_FORWARDED_HOST" => "evil.example",
        "HTTP_X_FORWARDED_PROTO" => "https",
      )
    expect(response.body).not_to include("<script")
    expect(warnings.last).to include("public_origin")
  end

  it "handles empty and tiny fragments without crashing and detects multi-chunk base tags" do
    html.replace(["", "\n", "<", "!", "DOCTYPE html><body></body>"])
    expect(profile_script["data-path"]).to eq("/mini-profiler-resources/")

    html.replace(["<", "b", "a", "s", "e", ' href="https://other.example/">', "<body></body>"])
    expect(profile_response.body).not_to include("<script")

    described_class.config.public_origin = "https://app.example:8443"
    expect(profile_script["data-path"]).to eq("https://app.example:8443/mini-profiler-resources/")
  end

  it "scans all fragments before rendering and injects only once at the final closing tag" do
    html.replace(["<!-- </body> -->", '<base href="https://other.example/"><body></body>'])
    expect(profile_response.body).not_to include("<script")

    described_class.config.public_origin = "https://app.example:8443"
    body = profile_response.body
    expect(body.scan("<script ").length).to eq(1)
    expect(body).to include('data-path="https://app.example:8443/mini-profiler-resources/"')
    expect(body).to start_with("<!-- </body> -->")
  end

  it "qualifies the script, stylesheet and API path with a configured public_origin even when the base tag spans fragments" do
    html.replace(["<head><Ba", 'Se href="//other.example/"></head>', "<body></body>"])
    described_class.config.public_origin = "https://app.example:8443"
    described_class.config.base_url_path = "/tools/mp/"
    described_class.config.content_security_policy_nonce = "nonce123"
    path = "https://app.example:8443/mounted/tools/mp/"
    expect(
      profile_script(
        "SCRIPT_NAME" => "/mounted",
        "HTTP_HOST" => "evil.example",
        "REMOTE_ADDR" => "127.0.0.1",
        "HTTP_X_FORWARDED_HOST" => "evil.example",
      ),
    ).to include(
      "src" => "#{path}includes.js?v=#{version}",
      "data-css-url" => "#{path}includes.css?v=#{version}",
      "data-path" => path,
      "nonce" => "nonce123",
    )
  end

  it "keeps root-relative URLs on ordinary pages even when a fragment ends with a lone angle bracket" do
    html.replace(%w[<div>hello< /div><body></body>])
    expect(profile_script["data-path"]).to eq("/mini-profiler-resources/")
  end

  it "respects asset hosts but resolves root-relative assets and results on the configured public_origin" do
    described_class.config.public_origin = "https://app.example:8443"
    assets_url =
      lambda do |name, _version, _env|
        name.end_with?(".js") ? "https://cdn.example/mp.js" : "/assets/mp.css"
      end
    described_class.config.merge!(assets_url: assets_url)
    expect(profile_script).to include(
      "src" => "https://cdn.example/mp.js",
      "data-css-url" => "https://app.example:8443/assets/mp.css",
      "data-path" => "https://app.example:8443/mini-profiler-resources/",
    )
  end

  it "matches an allowlist of origins using forwarded headers only behind a trusted proxy" do
    described_class.config.public_origin = %w[https://app.example:8443 https://public.example]
    headers = { "HTTP_X_FORWARDED_HOST" => "public.example", "HTTP_X_FORWARDED_PROTO" => "https" }
    expect(profile_script(headers.merge("REMOTE_ADDR" => "127.0.0.1"))["data-path"]).to eq(
      "https://public.example/mini-profiler-resources/",
    )
    expect(profile_script(headers.merge("REMOTE_ADDR" => "203.0.113.1"))["data-path"]).to eq(
      "https://app.example:8443/mini-profiler-resources/",
    )

    spoofed = {
      "REMOTE_ADDR" => "127.0.0.1",
      "HTTP_X_FORWARDED_HOST" => "evil.example",
      "HTTP_X_FORWARDED_PROTO" => "https",
    }
    expect(profile_response(spoofed).body).not_to include("<script")
  end

  it "validates origins returned by a public_origin callback" do
    described_class.config.public_origin = ->(_env) { "https://app.example:8443" }
    expect(profile_script["data-path"]).to eq("https://app.example:8443/mini-profiler-resources/")

    described_class.config.public_origin = ->(_env) { 'https://bad.example" onload="alert(1)' }
    expect(profile_response.body).not_to include("<script")
  end

  it "does not interpolate an invalid Host header into the script" do
    described_class.config.public_origin = ["https://app.example:8443"]
    script = profile_script("HTTP_HOST" => 'bad.example" onload="alert(1)')
    expect(script).not_to have_key("onload")
    expect(script["src"]).to be_nil.or start_with("https://app.example:8443/")
  end

  it "HTML-escapes script tag attributes including html_safe buffers and avoids chained placeholder expansion" do
    html.replace(["<body></body>"])
    safe_string =
      Class.new(String) do
        def html_safe?
          true
        end
      end
    described_class.config.html_container = safe_string.new('div[data-role="app"]')
    described_class.config.toggle_shortcut = "{cspNonce}"
    described_class.config.content_security_policy_nonce = ->(_env, _headers) do
      safe_string.new('n" onfocus="alert(1)')
    end

    body = profile_response.body
    expect(body).not_to include('onfocus="alert(1)"')
    expect(body).to include('nonce="n&quot; onfocus=&quot;alert(1)"')
    expect(body).to include('data-html-container="div[data-role=&quot;app&quot;]"')
    expect(body).to include('data-toggle-shortcut="{cspNonce}"')
  end

  it "skips script injection for unsafe SCRIPT_NAME values" do
    html.replace(["<body></body>"])
    [
      '/x" onfocus="alert(1)',
      "//evil.example",
      '/\\evil.example',
      "/a/../b",
      "/%2e%2e/evil",
      "/a/%2e%2e//evil",
      "https://evil.example",
      "javascript:alert(1)",
    ].each do |mount|
      response = profile_response("SCRIPT_NAME" => mount)
      expect(response.body).not_to include("<script"),
      "expected #{mount.inspect} to skip script injection"
    end
  end

  it "rejects unsafe assets_url values and falls back to default local assets" do
    html.replace(["<body></body>"])
    described_class.config.merge!(
      assets_url: ->(name, _version, _env) do
        if name.end_with?(".js")
          '/assets/bad" onload="alert(1)'
        else
          'https://cdn.example/x.css" onload="alert(1)'
        end
      end,
    )
    script = profile_script
    expect(script["src"]).to eq("/mini-profiler-resources/includes.js?v=#{version}")
    expect(script["data-css-url"]).to eq("/mini-profiler-resources/includes.css?v=#{version}")
    expect(script).not_to have_key("onload")
  end

  it "detects mixed-case <base> tags with any HTML tag delimiter" do
    [
      '<BASE href="https://other.example/">',
      "<BaSe\thref=\"https://other.example/\">",
      "<bAsE\nhref=\"https://other.example/\">",
      "<bASe\rhref=\"https://other.example/\">",
      "<BASE/>",
      "<BaSe>",
    ].each do |tag|
      html.replace([tag, "<body></body>"])
      expect(profile_response.body).not_to include("<script"), "expected #{tag.inspect} to skip"
    end
  end

  it "does not treat non-base tags like <basement> or Unicode long-s as <base>" do
    ["<basement>", "<basefont size=3>", "<ba\u017Fe>"].each do |tag|
      html.replace(["#{tag}<body></body>"])
      expect(profile_script["data-path"]).to eq("/mini-profiler-resources/"),
      "expected #{tag.inspect} to keep root-relative URLs"
    end
  end

  it "detects <base> tags split across 2..5 fragments at every offset and across large-chunk boundaries" do
    tag = '<BaSe href="https://other.example/">'

    # 2-chunk splits at every offset inside the 6-byte "<BaSe " prefix, with small and large chunks
    [0, 5000, 16_380].each do |pad_len|
      pad = "a" * pad_len
      (1..5).each do |offset|
        left = pad + tag.byteslice(0, offset)
        right = tag.byteslice(offset, tag.bytesize - offset) + ("b" * pad_len) + "<body></body>"
        html.replace([left, right])
        expect(profile_response.body).not_to include("<script"),
        "expected 2-chunk split at offset=#{offset} pad=#{pad_len} to be detected"
      end
    end

    # 3..5 fragment splits across every possible combination of cut points in the 6-byte prefix
    (3..5).each do |parts|
      (1..5)
        .to_a
        .combination(parts - 1) do |cuts|
          boundaries = [0, *cuts, tag.bytesize]
          frags = boundaries.each_cons(2).map { |a, b| tag.byteslice(a, b - a) }
          frags << "<body></body>"
          html.replace(frags)
          expect(profile_response.body).not_to include("<script"),
          "expected #{parts}-chunk split at #{cuts.inspect} to be detected"
        end
    end
  end

  it "detects a <base> tag appearing late in a large multi-chunk body" do
    filler = Array.new(40) { "<div>#{"x" * 1000}</div>" }
    html.replace([*filler, '<BASE href="https://other.example/">', "<body></body>"])
    expect(profile_response.body).not_to include("<script")

    described_class.config.public_origin = "https://app.example:8443"
    expect(profile_script["data-path"]).to eq("https://app.example:8443/mini-profiler-resources/")
  end

  it "detects <base> tags and injects safely with non-UTF-8 and invalid UTF-8 fragments" do
    latin1_base =
      "caf\xE9 <BaSe href=\"https://other.example/\">".dup.force_encoding(Encoding::ISO_8859_1)
    latin1_body = "<body>caf\xE9</body>".dup.force_encoding(Encoding::ISO_8859_1)
    html.replace([latin1_base, latin1_body])
    expect(profile_response.body.b).not_to include("<script".b)

    binary_ok = "bin\x00\xFF<body>ok</body>".b
    html.replace([binary_ok])
    expect(profile_response.body.b).to include('data-path="/mini-profiler-resources/"'.b)

    invalid_utf8 = "bad\xFFbytes <body>ok</body>".dup.force_encoding(Encoding::UTF_8)
    html.replace([invalid_utf8])
    expect(profile_response.body.b).to include('data-path="/mini-profiler-resources/"'.b)

    invalid_utf8_base =
      "bad\xFF<BASE href=\"x\"><body>ok</body>".dup.force_encoding(Encoding::UTF_8)
    html.replace([invalid_utf8_base])
    expect(profile_response.body.b).not_to include("<script".b)
  end

  it "handles frozen fragments without raising FrozenError" do
    profiler =
      described_class.new(
        lambda do |_env|
          [
            200,
            { Rack::CONTENT_TYPE => "text/html" },
            ["<div>hi</div>".freeze, "<body></body>".freeze],
          ]
        end,
      )
    response = Rack::MockRequest.new(profiler).get("https://app.example:8443/page")
    expect(response.body).to include('data-path="/mini-profiler-resources/"')

    base_profiler =
      described_class.new(
        lambda do |_env|
          [
            200,
            { Rack::CONTENT_TYPE => "text/html" },
            ['<base href="https://other.example/">'.freeze, "<body></body>".freeze],
          ]
        end,
      )
    base_response = Rack::MockRequest.new(base_profiler).get("https://app.example:8443/page")
    expect(base_response.body).not_to include("<script")
  end

  it "snapshots reused mutable body buffers so emitted bytes, base detection, and Content-Length agree" do
    reused_base_body =
      Class.new do
        def each
          buf = +'<base href="https://other.example/">'
          yield buf
          buf.clear
          buf << "<body>hello</body>"
          yield buf
          buf.clear
        end
      end

    profiler =
      described_class.new(
        ->(_env) { [200, { Rack::CONTENT_TYPE => "text/html" }, reused_base_body.new] },
      )
    response = Rack::MockRequest.new(profiler).get("https://app.example:8443/page")
    expect(response.body).to eq('<base href="https://other.example/"><body>hello</body>')
    expect(response.body).to match(%r{<base[\s/>]}i)
    expect(response.body).not_to include("<script")
    expect(response.headers[Rack::CONTENT_LENGTH]).to eq(response.body.bytesize.to_s)

    described_class.config.public_origin = "https://app.example:8443"
    qualified_response = Rack::MockRequest.new(profiler).get("https://app.example:8443/page")
    expect(qualified_response.body).to start_with('<base href="https://other.example/"><body>hello')
    expect(qualified_response.body).to include(
      'data-path="https://app.example:8443/mini-profiler-resources/"',
    )
    expect(qualified_response.headers[Rack::CONTENT_LENGTH]).to eq(
      qualified_response.body.bytesize.to_s,
    )

    described_class.reset_config
    described_class.config.storage_failure = ->(error) { raise error }
    reused_plain_body =
      Class.new do
        def each
          buf = +"<div>part1</div>"
          yield buf
          buf.replace("<body>part2</body>")
          yield buf
          buf.clear
        end
      end

    plain_profiler =
      described_class.new(
        ->(_env) { [200, { Rack::CONTENT_TYPE => "text/html" }, reused_plain_body.new] },
      )
    plain_response = Rack::MockRequest.new(plain_profiler).get("https://app.example:8443/page")
    expect(plain_response.body).to start_with("<div>part1</div><body>part2")
    expect(plain_response.body).not_to match(%r{<base[\s/>]}i)
    expect(plain_response.body.scan("<script ").length).to eq(1)
    expect(plain_response.body).to include('data-path="/mini-profiler-resources/"')
    expect(plain_response.headers[Rack::CONTENT_LENGTH]).to eq(plain_response.body.bytesize.to_s)
  end

  it "injects only once with accurate Content-Length when a body yields the same String object twice" do
    [false, true].each do |frozen_fragment|
      shared = +"<div>item</div></body>"
      shared.freeze if frozen_fragment
      duplicate_body =
        Class.new do
          def initialize(fragment)
            @fragment = fragment
          end

          def each
            yield @fragment
            yield @fragment
          end
        end

      profiler =
        described_class.new(
          ->(_env) { [200, { Rack::CONTENT_TYPE => "text/html" }, duplicate_body.new(shared)] },
        )
      response = Rack::MockRequest.new(profiler).get("https://app.example:8443/page")

      expect(shared).to eq("<div>item</div></body>")
      expect(response.body).to start_with("<div>item</div></body><div>item</div><script ")
      expect(response.body).to end_with("</body>")
      expect(response.body.scan("<script ").length).to eq(1)
      expect(response.body).not_to match(%r{<base[\s/>]}i)
      expect(response.headers[Rack::CONTENT_LENGTH]).to eq(response.body.bytesize.to_s)
    end
  end

  it "matches reference binary regex detection across random fragmentations and encodings" do
    reference_re = %r{<base[\s/>]}in
    store = Rack::MiniProfiler::MemoryStore.new
    profiler = described_class.new(->(_) { [200, {}, []] }, storage_instance: store)
    env = Rack::MockRequest.env_for("https://app.example:8443/page")
    context = described_class.create_current(env)

    check_fragments =
      lambda do |frags, label|
        expected_has_base = frags.map(&:b).join.match?(reference_re)
        context.inject_js = true
        _status, _headers, body =
          profiler.inject_profiler(
            env,
            200,
            { Rack::CONTENT_TYPE => "text/html" },
            frags,
            page_user: "u1",
          )
        rendered = +"".b
        body.each { |part| rendered << part.b }
        actual_has_base = !rendered.include?("<script".b)

        expect(actual_has_base).to eq(expected_has_base),
        "mismatch for #{label}: expected=#{expected_has_base} actual=#{actual_has_base} frags=#{frags.map(&:bytesize).inspect}"
      end

    base_variants = [
      '<base href="https://other.example/">',
      '<BASE href="https://other.example/">',
      "<BaSe\thref=\"/\">",
      "<bAsE\nhref=\"/\">",
      "<base\vhref=\"/\">",
      "<base\fhref=\"/\">",
      "<base\rhref=\"/\">",
      "<base/>",
      "<base>",
    ]
    non_base_decoys = [
      "<basement>",
      "<basefont size=3>",
      "<ba\u017Fe>",
      "<base\u00A0href=\"/\">",
      "<div><bas</div>",
      "café — 日本語 <baseX>",
      "<base",
    ]

    documents = []
    # Documents with <base> variants at varied offsets, with ASCII and UTF-8 prefixes
    base_variants.each_with_index do |variant, i|
      prefix = i.even? ? "<div>#{"x" * (i * 3)}</div>" : "<div>café—#{"é" * i}</div>"
      documents << "#{prefix}#{variant}"
      documents << variant
      documents << "<div>café</div>#{prefix}#{variant}<div>tail</div>"
    end
    non_base_decoys.each do |decoy|
      documents << decoy
      documents << "<div>café</div>#{decoy}<div>end</div>"
    end
    documents << "caf\xE9 <BaSe href=\"/\">".dup.force_encoding(Encoding::ISO_8859_1)
    documents << "caf\xE9 <basement>".dup.force_encoding(Encoding::ISO_8859_1)
    documents << "bin\x00\xFF<BASE/>".b
    documents << "bin\x00\xFF<basement>".b
    documents << "bad\xFF<BaSe\thref=\"/\">".dup.force_encoding(Encoding::UTF_8)
    documents << "bad\xFF<basement>".dup.force_encoding(Encoding::UTF_8)

    rng = Random.new(20_261_216)
    slice_randomly =
      lambda do |doc, max_chunk|
        frags = []
        pos = 0
        use_chars = doc.encoding == Encoding::UTF_8 && doc.valid_encoding? && rng.rand(2) == 0
        if use_chars
          len = doc.length
          while pos < len
            frags << "" if rng.rand(6) == 0
            step = rng.rand(1..max_chunk)
            frags << doc.slice(pos, step)
            pos += step
          end
        else
          len = doc.bytesize
          while pos < len
            frags << "".dup.force_encoding(doc.encoding) if rng.rand(6) == 0
            step = rng.rand(1..max_chunk)
            frags << doc.byteslice(pos, step)
            pos += step
          end
        end
        frags << "<body></body>".dup.force_encoding(doc.encoding)
        frags
      end

    documents.each do |doc|
      [1, 3, 5, 16].each do |max_chunk|
        3.times do
          frags = slice_randomly.call(doc, max_chunk)
          check_fragments.call(frags, "max_chunk=#{max_chunk} doc=#{doc.inspect}")
        end
      end
    end

    # Tags split at every byte offset across the 16 KB batch buffer boundary
    # and across small/large (4 KB) chunk transitions.
    tag = '<BaSe href="/">'
    (1..5).each do |split_at|
      head = tag.byteslice(0, split_at)
      rest = tag.byteslice(split_at, tag.bytesize - split_at)

      # Exact 16,384-byte buffer flush boundary via small chunks
      pad_to_flush = "a" * (16_384 - split_at)
      small_chunks = []
      pos = 0
      while pos < pad_to_flush.bytesize
        small_chunks << pad_to_flush.byteslice(pos, 1024)
        pos += 1024
      end
      small_chunks << head
      small_chunks << rest
      small_chunks << "<body></body>"
      check_fragments.call(small_chunks, "16KB buffer boundary split_at=#{split_at}")

      # Large (>= 4096) -> Large (>= 4096)
      check_fragments.call(
        [("a" * 5000) + head, rest + ("b" * 5000) + "<body></body>"],
        "large->large split_at=#{split_at}",
      )
      # Large (>= 4096) -> Tiny (1-byte chunks)
      check_fragments.call(
        [("a" * 5000) + head, *rest.chars, "<body></body>"],
        "large->tiny split_at=#{split_at}",
      )
      # Small (< 4096) -> Large (>= 4096)
      check_fragments.call(
        ["x" * 100, head, rest + ("b" * 5000) + "<body></body>"],
        "small->large split_at=#{split_at}",
      )
    end
  ensure
    described_class.current = nil
  end
end
