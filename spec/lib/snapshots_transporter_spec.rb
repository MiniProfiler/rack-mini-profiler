# frozen_string_literal: true

require "logger"
require "zlib"

describe Rack::MiniProfiler::SnapshotsTransporter do
  let(:url) { "https://example.com/dest" }
  let(:transporter) do
    config = Rack::MiniProfiler.config
    config.snapshots_transport_destination_url = url
    config.snapshots_transport_auth_key = "somepasswordhere"
    transporter = described_class.new(config)
    transporter.instance_variable_set(:@testing, true)
    transporter.max_buffer_size = 4
    transporter
  end

  let(:gzip_transporter) do
    config = Rack::MiniProfiler.config.dup
    config.snapshots_transport_destination_url = url
    config.snapshots_transport_auth_key = "somepasswordhere"
    config.snapshots_transport_gzip_requests = true
    transporter = described_class.new(config)
    transporter.instance_variable_set(:@testing, true)
    transporter.max_buffer_size = 4
    transporter
  end

  before do
    Rack::MiniProfiler::SnapshotsTransporter.class_variables.each do |name|
      Rack::MiniProfiler::SnapshotsTransporter.class_variable_set(name, 0)
    end
  end

  it "#ship keeps buffer size at max_buffer_size" do
    snapshots = 5.times.to_a.map { Rack::MiniProfiler::TimerStruct::Page.new({}) }
    snapshots.each { |s| transporter.ship(s) }
    expect(transporter.buffer.size).to eq(4)
    expect(transporter.buffer).to eq(snapshots[1..4])
  end

  it "#flush_buffer clears buffer if response is 200" do
    snapshot = Rack::MiniProfiler::TimerStruct::Page.new({})
    stub_request(:post, url).with(
      body: { snapshots: [snapshot] }.to_json,
      headers: {
        "Mini-Profiler-Transport-Auth" => "somepasswordhere",
      },
    ).to_return(status: 200, body: "", headers: {})
    transporter.ship(snapshot)
    transporter.flush_buffer
    expect(transporter.buffer.size).to eq(0)
  end

  it "#flush_buffer increments metric counters" do
    expect(Rack::MiniProfiler::SnapshotsTransporter.transported_snapshots_count).to eq(0)
    expect(Rack::MiniProfiler::SnapshotsTransporter.successful_http_requests_count).to eq(0)
    expect(Rack::MiniProfiler::SnapshotsTransporter.failed_http_requests_count).to eq(0)

    snapshot = Rack::MiniProfiler::TimerStruct::Page.new({})
    snapshot2 = Rack::MiniProfiler::TimerStruct::Page.new({})
    snapshot3 = Rack::MiniProfiler::TimerStruct::Page.new({})
    snapshot4 = Rack::MiniProfiler::TimerStruct::Page.new({})
    stub_request(:post, url).with(
      body: { snapshots: [snapshot, snapshot2] }.to_json,
      headers: {
        "Mini-Profiler-Transport-Auth" => "somepasswordhere",
      },
    ).to_return(status: 200, body: "", headers: {})
    transporter.ship(snapshot)
    transporter.ship(snapshot2)
    transporter.flush_buffer
    expect(Rack::MiniProfiler::SnapshotsTransporter.transported_snapshots_count).to eq(2)
    expect(Rack::MiniProfiler::SnapshotsTransporter.successful_http_requests_count).to eq(1)
    expect(Rack::MiniProfiler::SnapshotsTransporter.failed_http_requests_count).to eq(0)

    stub_request(:post, url).with(
      body: { snapshots: [snapshot3, snapshot4] }.to_json,
      headers: {
        "Mini-Profiler-Transport-Auth" => "somepasswordhere",
      },
    ).to_return(status: 500, body: "", headers: {})
    transporter.ship(snapshot3)
    transporter.ship(snapshot4)
    transporter.flush_buffer
    expect(Rack::MiniProfiler::SnapshotsTransporter.transported_snapshots_count).to eq(2)
    expect(Rack::MiniProfiler::SnapshotsTransporter.successful_http_requests_count).to eq(1)
    expect(Rack::MiniProfiler::SnapshotsTransporter.failed_http_requests_count).to eq(1)
  end

  it "#flush_buffer does not clear buffer if response is not 200" do
    stub_request(:post, url).to_return(status: 500, body: "", headers: {})
    transporter.ship(Rack::MiniProfiler::TimerStruct::Page.new({}))
    transporter.flush_buffer
    expect(transporter.buffer.size).to eq(1)
  end

  it "#flush_buffer does not error when buffer is empty" do
    transporter.flush_buffer
    transporter.flush_buffer
  end

  it "exponentially backs off when requests fail" do
    snapshot = Rack::MiniProfiler::TimerStruct::Page.new({})
    stub_request(:post, url).with(
      body: { snapshots: [snapshot] }.to_json,
      headers: {
        "Mini-Profiler-Transport-Auth" => "somepasswordhere",
      },
    ).to_return(status: 500, body: "", headers: {})
    transporter.ship(snapshot)
    expect(transporter.requests_interval).to eq(30)
    transporter.flush_buffer
    expect(transporter.requests_interval).to eq(32)
    transporter.flush_buffer
    expect(transporter.requests_interval).to eq(34)
    transporter.flush_buffer
    expect(transporter.requests_interval).to eq(38)
    expect(transporter.buffer).to eq([snapshot])
    8.times { transporter.flush_buffer }
    expect(transporter.requests_interval).to eq(2078)
    transporter.flush_buffer
    expect(transporter.requests_interval).to eq(60 * 60)
    expect(transporter.buffer).to eq([snapshot])

    stub_request(:post, url).with(
      body: { snapshots: [snapshot] }.to_json,
      headers: {
        "Mini-Profiler-Transport-Auth" => "somepasswordhere",
      },
    ).to_return(status: 200, body: "", headers: {})
    transporter.flush_buffer
    expect(transporter.requests_interval).to eq(30)
    expect(transporter.buffer).to eq([])
  end

  it "can gzip requests" do
    snapshot = Rack::MiniProfiler::TimerStruct::Page.new({})
    json = { snapshots: [snapshot] }.to_json
    stub_request(:post, url).to_return(status: 200, body: "", headers: {})
    expect(gzip_transporter.gzip_requests).to eq(true)
    gzip_transporter.ship(snapshot)
    gzip_transporter.flush_buffer
    expect(gzip_transporter.buffer.size).to eq(0)
    assert_requested(
      :post,
      url,
      headers: {
        "Mini-Profiler-Transport-Auth" => "somepasswordhere",
        "Content-Encoding" => "gzip",
      },
      times: 1,
    ) { |req| decompress(req.body) == json }
  end

  it "counts network errors as failures and keeps the buffer" do
    snapshot = Rack::MiniProfiler::TimerStruct::Page.new({})
    stub_request(:post, url).to_raise(Errno::ECONNREFUSED)
    transporter.ship(snapshot)
    expect { transporter.flush_buffer }.to output(/Errno::ECONNREFUSED/).to_stderr
    expect(Rack::MiniProfiler::SnapshotsTransporter.failed_http_requests_count).to eq(1)
    expect(transporter.requests_interval).to eq(32)
    expect(transporter.buffer).to eq([snapshot])
  end

  it "keeps the worker alive and backs off when flushing raises unexpectedly" do
    transporter.ship(Rack::MiniProfiler::TimerStruct::Page.new({}))
    allow(transporter).to receive(:flush_buffer).and_raise(NoMethodError)
    expect { transporter.send(:safe_flush) }.to output(/NoMethodError/).to_stderr
    expect(transporter.requests_interval).to eq(32)
  end

  describe "destination security" do
    def build(url, allow_http: nil)
      config = Rack::MiniProfiler::Config.default
      config.snapshots_transport_destination_url = url
      config.snapshots_transport_auth_key = "somepasswordhere"
      config.snapshots_transport_allow_http = allow_http unless allow_http.nil?
      transporter = described_class.new(config)
      transporter.instance_variable_set(:@testing, true)
      transporter
    end

    it "refuses plain http to a remote host and never sends the auth key" do
      transporter = nil
      expect { transporter = build("http://example.com/dest") }.to output(
        /must use https/,
      ).to_stderr
      transporter.ship(Rack::MiniProfiler::TimerStruct::Page.new({}))
      expect(transporter.buffer).to be_empty
      transporter.flush_buffer
      expect(a_request(:any, /example\.com/)).not_to have_been_made
    end

    it "logs to config.logger when set" do
      config = Rack::MiniProfiler::Config.default
      config.snapshots_transport_destination_url = "http://example.com/dest"
      config.logger = instance_double(Logger)
      expect(config.logger).to receive(:warn).with(/must use https/)
      described_class.new(config)
    end

    it "rejects invalid and non-http destinations" do
      expect { build("ftp://example.com/dest") }.to output(/must use https/).to_stderr
      expect { build("http://exa mple.com") }.to output(/invalid/).to_stderr
    end

    it "allows plain http to loopback hosts" do
      %w[http://localhost:3000/dest http://127.0.0.1/dest http://[::1]:8080/dest].each do |loopback|
        expect { build(loopback) }.not_to output.to_stderr
      end
      expect(described_class.secure_destination?(URI("http://localhost.example.com/"))).to eq(false)
      expect(described_class.secure_destination?(URI("http://10.0.0.1/"))).to eq(false)
      expect(described_class.secure_destination?(URI("https:///dest"))).to eq(false)
      expect(
        described_class.secure_destination?(URI("ftp://example.com/"), allow_http: true),
      ).to eq(false)
    end

    it "allows plain http when explicitly enabled" do
      transporter = build("http://example.com/dest", allow_http: true)
      snapshot = Rack::MiniProfiler::TimerStruct::Page.new({})
      stub_request(:post, "http://example.com/dest").to_return(status: 200, body: "")
      transporter.ship(snapshot)
      transporter.flush_buffer
      expect(transporter.buffer).to be_empty
    end
  end

  def compress(body)
    io = StringIO.new
    gzip_writer = Zlib::GzipWriter.new(io)
    gzip_writer.write(body)
    gzip_writer.close
    io.string
  end

  def decompress(gzipped_body)
    Zlib::GzipReader.new(StringIO.new(gzipped_body)).read
  end
end
