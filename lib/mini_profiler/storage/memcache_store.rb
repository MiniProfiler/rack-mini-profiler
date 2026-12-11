# frozen_string_literal: true

require 'json'
require 'securerandom'

module Rack
  class MiniProfiler
    class MemcacheStore < AbstractStore

      EXPIRES_IN_SECONDS = 60 * 60 * 24
      MAX_RETRIES        = 10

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
          require 'dalli' unless defined?(Dalli::Client)
          @client = Dalli::Client.new(nil, serializer: RawSerializer, compress: false)
        end
        @expires_in_seconds = args[:expires_in] || EXPIRES_IN_SECONDS
      end

      def alive?
        @client.alive!
        true
      rescue StandardError => error
        raise unless defined?(Dalli::RingError) && Dalli::RingError === error

        false
      end

      def save(page_struct)
        @client.set("#{@prefix}#{page_struct[:id]}", page_struct.to_storage_json, @expires_in_seconds, raw: true)
      end

      def load(id)
        TimerStruct::Page.from_storage_json(@client.get("#{@prefix}#{id}"))
      end

      def set_unviewed(user, id)
        update_unviewed(user) { |ids| ids | [id] }
      end

      def set_viewed(user, id)
        update_unviewed(user) { |ids| ids - [id] }
      end

      def set_all_unviewed(user, ids)
        @client.set(unviewed_key(user), ::JSON.generate(ids), @expires_in_seconds, raw: true)
      end

      def get_unviewed_ids(user)
        parse_array(@client.get(unviewed_key(user))).grep(String)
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

        if key1 && valid_cycle_at?(cycle_at, now, timeout)
          return [key1, key2].compact
        end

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

        raise ArgumentError, 'Configure Dalli with serializer: Rack::MiniProfiler::MemcacheStore::RawSerializer or omit client:'
      end

      def unviewed_key(user)
        "#{@prefix}-#{user}-v"
      end

      def update_unviewed(user)
        key = unviewed_key(user)
        MAX_RETRIES.times do
          updated = @client.cas(key, @expires_in_seconds, raw: true) do |raw|
            ids = parse_array(raw).grep(String)
            ::JSON.generate(yield(ids))
          end
          break if updated || @client.add(key, ::JSON.generate(yield([])), @expires_in_seconds, raw: true)
        end
      end

      def parse_array(raw)
        return [] unless String === raw

        raw = raw.dup.force_encoding(Encoding::UTF_8) unless raw.encoding == Encoding::UTF_8
        return [] unless raw.valid_encoding?

        values = ::JSON.parse(raw)
        Array === values ? values : []
      rescue ::JSON::ParserError
        []
      end
    end
  end
end
