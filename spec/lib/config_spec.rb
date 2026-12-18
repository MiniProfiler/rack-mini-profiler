# frozen_string_literal: true

module Rack
  describe MiniProfiler::Config do
    describe ".default" do
      it 'has "enabled" set to true' do
        expect(MiniProfiler::Config.default.enabled).to be(true)
      end
    end

    describe "authorization_mode" do
      before { @config = MiniProfiler::Config.default }

      it "is :allow_all by default" do
        expect(@config.authorization_mode).to be(:allow_all)
        expect(@config.authorization_required?).to be(false)
      end

      it "accepts symbol and string values for :allow_authorized and :allow_all" do
        @config.authorization_mode = "allow_authorized"
        expect(@config.authorization_mode).to be(:allow_authorized)
        expect(@config.authorization_required?).to be(true)

        @config.authorization_mode = "allow_all"
        expect(@config.authorization_mode).to be(:allow_all)
        expect(@config.authorization_required?).to be(false)
      end

      it 'is set to :allow_authorized when given :whitelist or "whitelist"' do
        [:whitelist, "whitelist"].each do |mode|
          expect { @config.authorization_mode = mode }.to output(<<~DEP).to_stderr
            [DEPRECATION] `:whitelist` authorization mode is deprecated. Please use `:allow_authorized` instead.
          DEP

          expect(@config.authorization_mode).to be(:allow_authorized)
        end
      end

      it "raises ArgumentError without mutating mode for unrecognized values" do
        @config.authorization_mode = :allow_authorized

        [:unknown_mode, "invalid", nil, false].each do |mode|
          expect { @config.authorization_mode = mode }.to raise_error(ArgumentError)
          expect(@config.authorization_mode).to be(:allow_authorized)
        end
      end

      it "normalizes and validates authorization_mode via merge!" do
        expect { @config.merge!(authorization_mode: :whitelist) }.to output(/deprecated/).to_stderr
        expect(@config.authorization_mode).to be(:allow_authorized)

        @config.merge!("authorization_mode" => "allow_all")
        expect(@config.authorization_mode).to be(:allow_all)

        @config.merge!("authorization_mode" => "allow_authorized")
        expect(@config.authorization_mode).to be(:allow_authorized)

        [:unknown_mode, nil, false].each do |invalid|
          expect { @config.merge!(authorization_mode: invalid) }.to raise_error(ArgumentError)
          expect(@config.authorization_mode).to be(:allow_authorized)
        end

        other = MiniProfiler::Config.default
        other.instance_variable_set(:@authorization_mode, :whitelist)
        expect { @config.merge!(other) }.to output(/deprecated/).to_stderr
        expect(@config.authorization_mode).to be(:allow_authorized)

        invalid_other = MiniProfiler::Config.default
        invalid_other.instance_variable_set(:@authorization_mode, false)
        expect { @config.merge!(invalid_other) }.to raise_error(ArgumentError)

        partial_other = MiniProfiler::Config.new
        @config.merge!(partial_other)
        expect(@config.authorization_mode).to be(:allow_authorized)
      end

      it "normalizes authorization_mode via merge! on Config subclasses" do
        subclass = Class.new(MiniProfiler::Config)
        sub_config = subclass.default
        sub_config.merge!(authorization_mode: "allow_authorized")
        expect(sub_config.authorization_mode).to be(:allow_authorized)
      end

      it "fails closed if authorization_mode is not explicitly :allow_all" do
        expect(MiniProfiler::Config.new.authorization_required?).to be(true)

        [:unexpected, nil, false, "allow_all"].each do |raw_mode|
          @config.instance_variable_set(:@authorization_mode, raw_mode)
          expect(@config.authorization_required?).to be(true)
        end
      end
    end

    describe "public_origin" do
      before { @config = MiniProfiler::Config.default }

      it "defaults to nil" do
        expect(@config.public_origin).to be_nil
      end

      it "normalizes valid origin strings and allowlists" do
        @config.public_origin = "HTTPS://App.Example:443"
        expect(@config.public_origin).to eq("https://app.example")

        @config.public_origin = "http://app.example:80"
        expect(@config.public_origin).to eq("http://app.example")

        @config.public_origin = "https://app.example:08443"
        expect(@config.public_origin).to eq("https://app.example:8443")

        @config.public_origin = "https://app.example:0443"
        expect(@config.public_origin).to eq("https://app.example")

        @config.public_origin = [
          "https://app.example:443",
          "HTTPS://APP.EXAMPLE",
          "http://[0:0:0:0:0:0:0:1]:3000",
        ]
        expect(@config.public_origin).to eq(["https://app.example", "http://[::1]:3000"])

        cb = ->(_env) { "https://app.example" }
        @config.public_origin = cb
        expect(@config.public_origin).to eq(cb)

        @config.public_origin = nil
        expect(@config.public_origin).to be_nil
      end

      it "rejects invalid origin values" do
        invalid = [
          "javascript:alert(1)",
          "https://app.example/path",
          "https://app.example?x=1",
          "https://app.example#frag",
          "https://user@app.example",
          "//app.example",
          "https://app.example:0",
          "https://app.example:70000",
          "https://..",
          "https://app..example",
          "http://[::::]",
          "http://[1234::5678::9]",
          [],
          %w[https://app.example https://bad.example/path],
          123,
        ]

        invalid.each do |value|
          expect { @config.public_origin = value }.to raise_error(ArgumentError),
          "expected #{value.inspect} to raise ArgumentError"
        end
      end

      it "validates public_origin via merge!" do
        @config.merge!(public_origin: "HTTPS://App.Example:8443")
        expect(@config.public_origin).to eq("https://app.example:8443")

        expect { @config.merge!(public_origin: "https://bad.example/path") }.to raise_error(
          ArgumentError,
        )
        expect(@config.public_origin).to eq("https://app.example:8443")
      end
    end

    describe "css_variables" do
      before { @config = MiniProfiler::Config.default }

      it "is empty by default" do
        expect(@config.css_variables).to eq({})
      end

      it "accepts known variables, with string or symbol names" do
        @config.css_variables = { "top_offset" => "var(--header-offset)", :z_index => 999 }
        expect(@config.css_variables).to eq(top_offset: "var(--header-offset)", z_index: "999")
      end

      it "rejects unknown variables without changing the current ones" do
        @config.css_variables = { badge_color: "red" }
        expect { @config.css_variables = { badge_colour: "red" } }.to raise_error(
          ArgumentError,
          /badge_colour/,
        )
        expect(@config.css_variables).to eq(badge_color: "red")
      end
    end
  end
end
