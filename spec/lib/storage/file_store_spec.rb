# frozen_string_literal: true

describe Rack::MiniProfiler::FileStore do

  context 'page struct' do

    before do
      tmp = File.expand_path(__FILE__ + "/../../../tmp")
      Dir::mkdir(tmp) unless File.exist?(tmp)
      @store = Rack::MiniProfiler::FileStore.new(path: tmp)
    end

    describe 'allowed_tokens' do

      it 'returns tokens' do
        base_time = 1_700_000_000.0
        allow(@store).to receive(:wall_time).and_return(base_time)

        @store.flush_tokens

        tokens = @store.allowed_tokens
        expect(tokens.length).to eq(1)
        expect(tokens).to eq(@store.allowed_tokens)

        allow(@store).to receive(:wall_time).and_return(base_time + 1)
        new_tokens = @store.allowed_tokens
        expect(new_tokens.length).to eq(1)
        expect(new_tokens).to eq(tokens)

        # Minor backward clock skew within slack does not force a rotation
        allow(@store).to receive(:wall_time).and_return(base_time - 60)
        expect(@store.allowed_tokens).to eq(tokens)

        allow(@store).to receive(:wall_time).and_return(base_time + Rack::MiniProfiler::AbstractStore::MAX_TOKEN_AGE + 1)
        new_tokens = @store.allowed_tokens
        expect(new_tokens.length).to eq(2)
        expect((new_tokens - tokens).length).to eq(1)
      end

      it 'does not depend on CLOCK_MONOTONIC across reboots or hosts' do
        base_time = 1_700_000_000.0
        allow(@store).to receive(:wall_time).and_return(base_time)

        @store.flush_tokens
        tokens = nil
        clock_travel(100_000.0) do
          tokens = @store.allowed_tokens
        end

        # Simulate a reboot resetting CLOCK_MONOTONIC near zero
        rotated = nil
        clock_travel(1.0) do
          expect(@store.allowed_tokens).to eq(tokens)
          allow(@store).to receive(:wall_time).and_return(base_time + Rack::MiniProfiler::AbstractStore::MAX_TOKEN_AGE + 1)
          rotated = @store.allowed_tokens
          expect(rotated.length).to eq(2)
          expect(rotated).to include(tokens.first)
        end

        # Simulate another host with much higher monotonic uptime
        clock_travel(100_000_000.0) do
          expect(@store.allowed_tokens).to eq(rotated)
        end
      end

      it 'smoothly rotates legacy monotonic, far-future, or malformed token records' do
        base_time = 1_700_000_000.0
        allow(@store).to receive(:wall_time).and_return(base_time)

        cache = @store.instance_variable_get(:@auth_token_cache)

        legacy_token = SecureRandom.hex
        cache[""] = [legacy_token, nil, 500_000.0]
        tokens = @store.allowed_tokens
        expect(tokens.length).to eq(2)
        expect(tokens[1]).to eq(legacy_token)

        far_future_token = SecureRandom.hex
        cache[""] = [far_future_token, nil, base_time + Rack::MiniProfiler::AbstractStore::MAX_TOKEN_AGE * 10]
        tokens = @store.allowed_tokens
        expect(tokens.length).to eq(2)
        expect(tokens[1]).to eq(far_future_token)

        [Float::NAN, Float::INFINITY, Complex(1, 0)].each do |bad_cycle_at|
          token = SecureRandom.hex
          cache[""] = [token, nil, bad_cycle_at]
          tokens = @store.allowed_tokens
          expect(tokens.length).to eq(2)
          expect(tokens[1]).to eq(token)
        end

        # Non-array payload (even a 32-char string) must not be promoted to token2
        stray_string = SecureRandom.hex
        cache[""] = stray_string
        tokens = @store.allowed_tokens
        expect(tokens.length).to eq(1)
        expect(tokens).not_to include(stray_string)
      end

      it 'does not rewrite the token file when tokens have not cycled' do
        base_time = 1_700_000_000.0
        allow(@store).to receive(:wall_time).and_return(base_time)

        @store.flush_tokens
        tokens = @store.allowed_tokens

        cache = @store.instance_variable_get(:@auth_token_cache)
        expect(cache).not_to receive(:[]=)
        expect(@store.allowed_tokens).to eq(tokens)
      end
    end

    describe 'storage' do

      it 'can store a PageStruct and retrieve it' do
        page_struct = Rack::MiniProfiler::TimerStruct::Page.new({})
        page_struct[:id] = "XYZ"
        page_struct[:random] = "random"
        @store.save(page_struct)
        page_struct = @store.load('XYZ')
        expect(page_struct[:random]).to eq("random")
        expect(page_struct[:id]).to eq("XYZ")
      end

      it 'can list unviewed items for a user' do
        @store.set_unviewed('a', 'XYZ')
        @store.set_unviewed('a', 'ABC')
        expect(@store.get_unviewed_ids('a').sort.to_a).to eq(['XYZ', 'ABC'].sort.to_a)
      end

      it 'can set all unviewed items for a user' do
        @store.set_unviewed('a', 'XYZ')
        @store.set_unviewed('a', 'ABC')
        @store.set_all_unviewed('a', %w(111 222))
        expect(@store.get_unviewed_ids('a')).to eq(['111', '222'])
        @store.set_all_unviewed('a', [])
      end

      it 'can set an item to viewed once it is unviewed' do
        @store.set_unviewed('a', 'XYZ')
        @store.set_unviewed('a', 'ABC')
        @store.set_viewed('a', 'XYZ')
        expect(@store.get_unviewed_ids('a')).to eq(['ABC'])
      end

    end

  end

end
