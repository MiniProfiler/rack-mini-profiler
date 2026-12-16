# frozen_string_literal: true

describe Rack::MiniProfiler::TimerStruct::Base do
  before { @timer = Rack::MiniProfiler::TimerStruct::Base.new("Mini" => "Profiler") }

  it "has the the Mini attribute" do
    expect(@timer["Mini"]).to eq("Profiler")
  end

  it "allows us to set any attribute we want" do
    @timer[:hello] = "World"
    expect(@timer[:hello]).to eq("World")
  end

  describe "to_json" do
    before do
      @timer[:ice_ice] = "Baby"
      @json = @timer.to_json
    end

    it "has a JSON value" do
      expect(@json).not_to be_nil
    end

    it "does not add a second (nil) argument if no arguments were passed" do
      expect(::JSON).to receive(:generate)
        .once
        .with(@timer.attributes, max_nesting: 100)
        .and_return(nil)
      @timer.to_json
    end

    it "supports state, option hash, keyword options, and nil arguments with matching arity" do
      expect(described_class.instance_method(:to_json).arity).to eq(-1)

      state = ::JSON::State.new(max_nesting: 50)
      expect(::JSON.parse(@timer.to_json(state))).to eq("Mini" => "Profiler", "ice_ice" => "Baby")
      expect(::JSON.parse(@timer.to_json({ max_nesting: 50 }))).to eq(
        "Mini" => "Profiler",
        "ice_ice" => "Baby",
      )
      expect(::JSON.parse(@timer.to_json(max_nesting: 50))).to eq(
        "Mini" => "Profiler",
        "ice_ice" => "Baby",
      )
      expect(::JSON.parse(@timer.to_json(nil))).to eq("Mini" => "Profiler", "ice_ice" => "Baby")
    end

    it "preserves Page#to_json arity and multi-argument forwarding semantics" do
      page = Rack::MiniProfiler::TimerStruct::Page.new("PATH_INFO" => "/books")
      expect(Rack::MiniProfiler::TimerStruct::Page.instance_method(:to_json).arity).to eq(-1)
      state = ::JSON::State.new(max_nesting: 50)
      expect(::JSON.parse(page.to_json(state))["request_path"]).to eq("/books")
      expect(::JSON.parse(page.to_json({ max_nesting: 50 }))["request_path"]).to eq("/books")
    end

    describe "deserialized" do
      before { @deserialized = ::JSON.parse(@json) }

      it "produces a hash" do
        expect(@deserialized.is_a?(Hash)).to be(true)
      end

      it "has the element we added" do
        expect(@deserialized["ice_ice"]).to eq("Baby")
      end
    end
  end
end
