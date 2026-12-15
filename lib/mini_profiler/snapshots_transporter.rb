# frozen_string_literal: true

require "ipaddr"
require "net/http"
require "stringio"
require "uri"

class ::Rack::MiniProfiler::SnapshotsTransporter
  @@transported_snapshots_count = 0
  @@successful_http_requests_count = 0
  @@failed_http_requests_count = 0

  class << self
    def transported_snapshots_count
      @@transported_snapshots_count
    end

    def successful_http_requests_count
      @@successful_http_requests_count
    end

    def failed_http_requests_count
      @@failed_http_requests_count
    end

    def transport(snapshot)
      @transporter ||= self.new(Rack::MiniProfiler.config)
      @transporter.ship(snapshot)
    end

    # The auth key and snapshots (SQL, paths, custom fields) must not travel in
    # cleartext. Plain HTTP is allowed only for loopback hosts or when
    # explicitly opted into via config.snapshots_transport_allow_http.
    def secure_destination?(uri, allow_http: false)
      return false unless URI::HTTP === uri && uri.hostname && !uri.hostname.empty?
      return true if uri.scheme == "https"
      allow_http || loopback?(uri.hostname)
    end

    def loopback?(host)
      return true if host.casecmp?("localhost")
      IPAddr.new(host).loopback?
    rescue IPAddr::InvalidAddressError
      false
    end
  end

  attr_reader :buffer
  attr_accessor :max_buffer_size, :gzip_requests

  def initialize(config)
    @logger = config.logger
    @uri = destination_uri(config)
    @auth_key = config.snapshots_transport_auth_key
    @gzip_requests = config.snapshots_transport_gzip_requests
    @thread = nil
    @thread_mutex = Mutex.new
    @buffer = []
    @buffer_mutex = Mutex.new
    @max_buffer_size = 100
    @consecutive_failures_count = 0
    @testing = false
  end

  def ship(snapshot)
    return unless @uri
    @buffer_mutex.synchronize do
      @buffer << snapshot
      @buffer.shift if @buffer.size > @max_buffer_size
    end
    @thread_mutex.synchronize { start_thread }
  end

  def flush_buffer
    buffer_content = @buffer_mutex.synchronize { @buffer.dup if @buffer.size > 0 }
    if buffer_content
      headers = {
        "Content-Type" => "application/json",
        "Mini-Profiler-Transport-Auth" => @auth_key,
      }
      json = { snapshots: buffer_content }.to_json
      body =
        if @gzip_requests
          require "zlib"
          io = StringIO.new
          gzip_writer = Zlib::GzipWriter.new(io)
          gzip_writer.write(json)
          gzip_writer.close
          headers["Content-Encoding"] = "gzip"
          io.string
        else
          json
        end
      request = Net::HTTP::Post.new(@uri, headers)
      request.body = body
      http = Net::HTTP.new(@uri.hostname, @uri.port)
      http.use_ssl = @uri.scheme == "https"
      res =
        begin
          http.request(request)
        rescue StandardError => e
          log("MiniProfiler snapshots transport failed: #{e.class}")
          nil
        end
      if res && res.code.to_i == 200
        @@successful_http_requests_count += 1
        @@transported_snapshots_count += buffer_content.size
        @buffer_mutex.synchronize { @buffer -= buffer_content }
        @consecutive_failures_count = 0
      else
        @@failed_http_requests_count += 1
        @consecutive_failures_count += 1
      end
    end
  end

  def requests_interval
    [30 + backoff_delay, 60 * 60].min
  end

  private

  def destination_uri(config)
    uri = URI(config.snapshots_transport_destination_url.to_s)
    if self.class.secure_destination?(uri, allow_http: config.snapshots_transport_allow_http)
      return uri
    end
    log(
      "MiniProfiler snapshots transport disabled: snapshots_transport_destination_url must use https " \
        "(plain http is allowed for loopback hosts or with snapshots_transport_allow_http = true)",
    )
    nil
  rescue URI::InvalidURIError
    log("MiniProfiler snapshots transport disabled: invalid snapshots_transport_destination_url")
    nil
  end

  def log(message)
    @logger ? @logger.warn(message) : warn(message)
  end

  def backoff_delay
    return 0 if @consecutive_failures_count == 0
    2**@consecutive_failures_count
  end

  def start_thread
    return if @thread&.alive? || @testing
    @thread =
      Thread.new do
        while true
          sleep requests_interval
          safe_flush
        end
      end
  end

  # Never let an unexpected error end the worker thread.
  def safe_flush
    flush_buffer
  rescue StandardError => e
    @consecutive_failures_count += 1
    log("MiniProfiler snapshots transport failed: #{e.class}")
  end
end
