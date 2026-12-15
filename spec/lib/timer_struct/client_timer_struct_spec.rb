# frozen_string_literal: true

require "yaml"

describe Rack::MiniProfiler::TimerStruct::Client do
  let(:described) { Rack::MiniProfiler::TimerStruct::Client }

  def new_page
    Rack::MiniProfiler::TimerStruct::Page.new({})
  end

  def fixture(name)
    YAML.safe_load(File.open(File.dirname(__FILE__) + "/../../fixtures/#{name}.yml"))
  end

  before { @client = described.new }

  it "defaults to no attributes" do
    expect(::JSON.parse(@client.to_json)).to be_empty
  end

  describe "init_from_form_data" do
    describe "without a form" do
      before { @client = described.init_from_form_data({}, new_page) }

      it "is null" do
        expect(@client).to be_nil
      end
    end

    describe "with a simple request" do
      before { @client = described.init_from_form_data(fixture(:simple_client_request), new_page) }

      it "has the correct RedirectCount" do
        expect(@client[:redirect_count]).to eq(1)
      end

      it "has Timings" do
        expect(@client.timings).not_to be_empty
      end

      describe "bob.js" do
        before { @bob = @client.timings.find { |t| t["Name"] == "bob.js" } }

        it "has it in the timings" do
          expect(@bob).not_to be_nil
        end

        it "has the correct duration" do
          expect(@bob["Duration"]).to eq(6)
        end
      end

      describe "Navigation" do
        before { @nav = @client.timings.find { |t| t["Name"] == "Navigation" } }

        it "has a Timing for the Navigation" do
          expect(@nav).not_to be_nil
        end

        it "has the correct start" do
          expect(@nav["Start"]).to eq(0)
        end

        it "has the correct duration" do
          expect(@nav["Duration"]).to eq(16)
        end
      end

      describe "Simple" do
        before { @simple = @client.timings.find { |t| t["Name"] == "Simple" } }

        it "has a Timing for the Simple" do
          expect(@simple).not_to be_nil
        end

        it "has the correct start" do
          expect(@simple["Start"]).to eq(1)
        end

        it "has the correct duration" do
          expect(@simple["Duration"]).to eq(10)
        end
      end
    end

    describe "with some odd values" do
      before { @client = described.init_from_form_data(fixture(:weird_client_request), new_page) }

      it "has the correct redirect_count" do
        expect(@client.redirect_count).to eq(99)
      end

      it "has Timings" do
        expect(@client.timings).not_to be_empty
      end

      it "has no timing when the start is before Navigation" do
        expect(@client.timings.find { |t| t["Name"] == "Previous" }).to be_nil
      end

      describe "weird" do
        before { @weird = @client.timings.find { |t| t["Name"] == "Weird" } }

        it "has a Timing for the Weird" do
          expect(@weird).not_to be_nil
        end

        it "has the correct start" do
          expect(@weird["Start"]).to eq(11)
        end

        it "has a 0 duration because start time is greater than end time" do
          expect(@weird["Duration"]).to eq(0)
        end
      end

      describe "differentFormat" do
        before { @diff = @client.timings.find { |t| t["Name"] == "differentFormat" } }

        it "has a Timing for the differentFormat" do
          expect(@diff).not_to be_nil
        end

        it "has the correct start" do
          expect(@diff["Start"]).to eq(1)
        end

        it "has a -1 duration because the format was different" do
          expect(@diff["Duration"]).to eq(-1)
        end
      end
    end
  end
end
