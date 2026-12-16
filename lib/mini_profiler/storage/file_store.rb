# frozen_string_literal: true

require "digest/sha2"
require "fileutils"
require "json"
require "securerandom"
require "tempfile"

module Rack
  class MiniProfiler
    class FileStore < AbstractStore
      # Sub-class thread so we have a named thread (useful for debugging in Thread.list).
      class CacheCleanupThread < Thread
      end

      class FileCache
        MAX_PATH_CACHE_SIZE = 1024
        MAX_CACHED_KEY_BYTES = 256

        def initialize(path, prefix)
          @path = path
          @prefix = prefix
          @path_prefix = ::File.join(@path, "#{@prefix}_")
          @path_cache = {}
          @path_cache_lock = Mutex.new
        end

        def [](key)
          data = read(key)
          return unless data && data.force_encoding(Encoding::UTF_8).valid_encoding?

          ::JSON.parse(data)
        rescue ::JSON::ParserError
          nil
        end

        def []=(key, val)
          write(key, ::JSON.generate(val))
        end

        def read(key)
          ::File.binread(path(key))
        rescue SystemCallError
          nil
        end

        def write(key, data)
          Tempfile.create(".mp_cache-", @path, binmode: true) do |file|
            file.write(data)
            file.close
            ::File.rename(file.path, path(key))
          end
        end

        def delete(key)
          ::File.delete(path(key))
        rescue Errno::ENOENT
          nil
        end

        def exist?(key)
          ::File.file?(path(key))
        end

        private

        def path(key)
          key_str = String === key ? key : key.to_s
          if key_str.bytesize <= MAX_CACHED_KEY_BYTES
            cached = @path_cache_lock.synchronize { @path_cache[key_str] }
            return cached if cached

            full_path = "#{@path_prefix}#{Digest::SHA256.hexdigest(key_str)}"
            @path_cache_lock.synchronize do
              if @path_cache.size >= MAX_PATH_CACHE_SIZE && !@path_cache.key?(key_str)
                @path_cache.shift
              end
              @path_cache[key_str] = full_path
            end
            full_path
          else
            "#{@path_prefix}#{Digest::SHA256.hexdigest(key_str)}"
          end
        end
      end

      EXPIRES_IN_SECONDS = 60 * 60 * 24

      def initialize(args = nil)
        args ||= {}
        @path = args[:path]
        @expires_in_seconds = args[:expires_in] || EXPIRES_IN_SECONDS
        raise ArgumentError.new :path unless @path
        FileUtils.mkdir_p(@path)

        @timer_struct_cache = FileCache.new(@path, "mp_timers")
        @timer_struct_lock = Mutex.new
        @user_view_cache = FileCache.new(@path, "mp_views")
        @user_view_lock = Mutex.new

        @auth_token_cache = FileCache.new(@path, "tokens")
        @auth_token_lock = Mutex.new

        me = self
        t =
          CacheCleanupThread.new do
            interval = 10
            cleanup_cache_cycle = 3600
            cycle_count = 1

            until Thread.current[:should_exit]
              # We don't want to hit the filesystem every 10s to clean up the cache so we need to do a bit of
              # accounting to avoid sleeping that entire time.  We don't want to sleep for the entire period because
              # it means the thread will stay live in hot deployment scenarios, keeping a potentially large memory
              # graph from being garbage collected upon undeploy.
              if cycle_count * interval >= cleanup_cache_cycle
                cycle_count = 1
                begin
                  me.cleanup_cache
                rescue StandardError
                  # A failed sweep should not prevent later ones.
                end
              end

              sleep(interval)
              cycle_count += 1
            end
          end

        at_exit { t[:should_exit] = true }
      end

      def save(page_struct)
        json = page_struct.to_storage_json
        result =
          @timer_struct_lock.synchronize { @timer_struct_cache.write(page_struct[:id], json) }
        # A separate atomic file per graph avoids lost updates across workers.
        index_flamegraph(page_struct) do |owner, summary|
          FileCache.new(@path, flamegraph_prefix(owner))[summary[:id]] = summary
        end
        result
      end

      def load(id)
        raw = @timer_struct_lock.synchronize { @timer_struct_cache.read(id) }
        TimerStruct::Page.from_storage_json(raw) if raw
      end

      def flamegraphs(user)
        return [] unless (target = TimerStruct::Page.owner(user))
        prefix = "#{flamegraph_prefix(target)}_"
        Dir
          .children(@path)
          .filter_map do |name|
            next unless name.start_with?(prefix)
            summary = parse_flamegraph_summary(read_sidecar(::File.join(@path, name)))
            summary if summary && @timer_struct_cache.exist?(summary[:id])
          end
      end

      def set_unviewed(user, id)
        @user_view_lock.synchronize do
          current = unviewed_ids(user) || []
          current << id if String === id
          current.uniq!
          @user_view_cache[user] = current
        end
      end

      def set_viewed(user, id)
        @user_view_lock.synchronize do
          ids = @user_view_cache[user]
          return unless Array === ids

          current = ids.select { |i| String === i && @timer_struct_cache.exist?(i) }
          deleted = current.delete(id)
          current.uniq!
          return if !deleted && current.size == ids.size

          @user_view_cache[user] = current
        end
      end

      def set_all_unviewed(user, ids)
        @user_view_lock.synchronize { @user_view_cache[user] = ids.grep(String).uniq }
      end

      def get_unviewed_ids(user)
        @user_view_lock.synchronize { unviewed_ids(user) }
      end

      def flush_tokens
        @auth_token_lock.synchronize { @auth_token_cache.delete("") }
      end

      def allowed_tokens
        @auth_token_lock.synchronize do
          cached = @auth_token_cache[""]
          token1, token2, cycle_at = Array === cached ? cached : nil
          token1 = nil unless String === token1 && token1.length == 32
          token2 = nil unless String === token2 && token2.length == 32

          now = wall_time
          timeout = Rack::MiniProfiler::AbstractStore::MAX_TOKEN_AGE

          unless token1 && valid_cycle_at?(cycle_at, now, timeout)
            token2 = token1
            token1 = SecureRandom.hex
            cycle_at = now + timeout
            @auth_token_cache[""] = [token1, token2, cycle_at]
          end

          [token1, token2].compact
        end
      end

      def cleanup_cache
        files = Dir.children(@path)
        cutoff = Time.now - @expires_in_seconds
        @timer_struct_lock.synchronize { delete_expired_files(files, "mp_timers_", cutoff) }
        @user_view_lock.synchronize { delete_expired_files(files, "mp_views_", cutoff) }
        delete_expired_files(files, "mp_flamegraphs_", cutoff)
        delete_expired_files(files, ".mp_cache-", cutoff)
      end

      private

      def flamegraph_prefix(user)
        "mp_flamegraphs_#{Digest::SHA256.hexdigest(user)}"
      end

      def read_sidecar(path)
        ::File.binread(path) if ::File.lstat(path).file?
      rescue SystemCallError
        nil
      end

      def unviewed_ids(user)
        ids = @user_view_cache[user]
        ids.select { |id| String === id && @timer_struct_cache.exist?(id) } if Array === ids
      end

      def delete_expired_files(files, prefix, cutoff)
        files.each do |name|
          next unless name.start_with?(prefix)

          path = ::File.join(@path, name)
          stat = ::File.lstat(path)
          ::File.delete(path) if stat.file? && stat.mtime < cutoff
        rescue Errno::ENOENT
          # Another process may have renamed or removed the file.
        end
      end
    end
  end
end
