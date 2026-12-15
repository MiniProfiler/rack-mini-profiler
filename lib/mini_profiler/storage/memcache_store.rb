# frozen_string_literal: true

require "json"
require "securerandom"

module Rack
  class MiniProfiler
    class MemcacheStore < AbstractStore
      EXPIRES_IN_SECONDS = 60 * 60 * 24
      MAX_RETRIES = 10

      # Dalli chooses its read serializer based on the stored flags, not the raw write option.
      # Leave the bytes untouched so the store's JSON parser handles all payloads.
      module RawSerializer
        def self.load(data)
          data
        end

        def self.dump(data)
          data
        end
      end

      def initialize(args = nil)
        args ||= {}

        @prefix = args[:prefix] || "MPMemcacheStore"
        # Do not read entries from the old cache format.
        @prefix += "-#{Rack::MiniProfiler::VERSION}-json:"

        @client = args[:client]
        if @client
          validate_client_serializer
        else
          require "dalli" unless defined?(Dalli::Client)
          @client = Dalli::Client.new(nil, serializer: RawSerializer, compress: false)
        end
        @expires_in_seconds = (args[:expires_in] || EXPIRES_IN_SECONDS).to_i
      end

      def alive?
        @client.alive!
        true
      rescue StandardError => error
        raise unless defined?(Dalli::RingError) && Dalli::RingError === error

        false
      end

      def save(page_struct)
        @client.set(
          "#{@prefix}#{page_struct[:id]}",
          page_struct.to_storage_json,
          @expires_in_seconds,
          raw: true,
        )
      end

      def load(id)
        TimerStruct::Page.from_storage_json(@client.get("#{@prefix}#{id}"))
      end

      def set_unviewed(user, id)
        update_unviewed(user) do |entries, expiry|
          entries[id] ||= expiry if String === id
          entries
        end
      end

      def set_viewed(user, id)
        update_unviewed(user) do |entries|
          entries.delete(id)
          entries
        end
      end

      def set_all_unviewed(user, ids)
        update_unviewed(user) do |entries, expiry|
          ids.grep(String).to_h { |id| [id, entries.fetch(id, expiry)] }
        end
      end

      def get_unviewed_ids(user)
        live_entries(unviewed_entries(@client.get(unviewed_key(user)))).keys
      end

      def flush_tokens
        @client.delete("#{@prefix}-tokens")
      end

      def allowed_tokens
        key = "#{@prefix}-tokens"
        key1, key2, cycle_at = parse_array(@client.get(key))
        key1 = nil unless String === key1 && key1.length == 32
        key2 = nil unless String === key2 && key2.length == 32
        now = wall_time
        timeout = Rack::MiniProfiler::AbstractStore::MAX_TOKEN_AGE

        return [key1, key2].compact if key1 && valid_cycle_at?(cycle_at, now, timeout)

        # cycle keys
        key2 = key1
        key1 = SecureRandom.hex
        cycle_at = now + timeout

        @client.set(key, ::JSON.generate([key1, key2, cycle_at]), nil, raw: true)

        [key1, key2].compact
      end

      private

      def validate_client_serializer
        return unless defined?(Dalli::Client) && Dalli::Client === @client

        # Dalli has no public reader for the client options. Require the raw
        # serializer because reads may decode flagged values before we see them.
        options = @client.instance_variable_get(:@options)
        return if options && options[:serializer].equal?(RawSerializer)

        raise ArgumentError,
              "Configure Dalli with serializer: Rack::MiniProfiler::MemcacheStore::RawSerializer or omit client:"
      end

      def unviewed_key(user)
        "#{@prefix}-#{user}-v"
      end

      # Updating a user's list renews its TTL, but not the individual pages.
      # Keep each deadline across CAS retries and list truncation.
      def update_unviewed(user)
        key = unviewed_key(user)
        expiry = entry_expiry
        MAX_RETRIES.times do
          updated =
            @client.cas(key, @expires_in_seconds, raw: true) do |raw|
              entries = yield(unviewed_entries(raw), expiry)
              ::JSON.generate(live_entries(entries))
            end
          if updated ||
               @client.add(key, ::JSON.generate(yield({}, expiry)), @expires_in_seconds, raw: true)
            break
          end
        end
      end

      def entry_expiry
        @expires_in_seconds == 0 ? 0 : wall_time + @expires_in_seconds
      end

      def unviewed_entries(raw)
        values = parse_json(raw)
        case values
        when Hash
          values
        when Array
          # Older lists contained only IDs, with no individual deadlines.
          expiry = entry_expiry
          values.grep(String).to_h { |id| [id, expiry] }
        else
          {}
        end
      end

      def live_entries(entries)
        now = wall_time
        entries.keep_if { |_id, expiry| Numeric === expiry && (expiry == 0 || expiry > now) }
      end

      def parse_json(raw)
        return unless String === raw

        raw = raw.dup.force_encoding(Encoding::UTF_8) unless raw.encoding == Encoding::UTF_8
        return unless raw.valid_encoding?

        ::JSON.parse(raw)
      rescue ::JSON::ParserError
        nil
      end

      def parse_array(raw)
        values = parse_json(raw)
        Array === values ? values : []
      end
    end
  end
end
