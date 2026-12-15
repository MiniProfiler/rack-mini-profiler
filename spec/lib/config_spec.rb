# frozen_string_literal: true

module Rack
  describe MiniProfiler::Config do

    describe '.default' do
      it 'has "enabled" set to true' do
        expect(MiniProfiler::Config.default.enabled).to be(true)
      end
    end

    describe 'authorization_mode' do
      before do
        @config = MiniProfiler::Config.default
      end

      it 'is :allow_all by default' do
        expect(@config.authorization_mode).to be(:allow_all)
        expect(@config.authorization_required?).to be(false)
      end

      it 'accepts symbol and string values for :allow_authorized and :allow_all' do
        @config.authorization_mode = 'allow_authorized'
        expect(@config.authorization_mode).to be(:allow_authorized)
        expect(@config.authorization_required?).to be(true)

        @config.authorization_mode = 'allow_all'
        expect(@config.authorization_mode).to be(:allow_all)
        expect(@config.authorization_required?).to be(false)
      end

      it 'is set to :allow_authorized when given :whitelist or "whitelist"' do
        [:whitelist, 'whitelist'].each do |mode|
          expect { @config.authorization_mode = mode }.to output(<<~DEP).to_stderr
            [DEPRECATION] `:whitelist` authorization mode is deprecated. Please use `:allow_authorized` instead.
          DEP

          expect(@config.authorization_mode).to be(:allow_authorized)
        end
      end

      it 'raises ArgumentError without mutating mode for unrecognized values' do
        @config.authorization_mode = :allow_authorized

        [:unknown_mode, 'invalid', nil, false].each do |mode|
          expect { @config.authorization_mode = mode }.to raise_error(ArgumentError)
          expect(@config.authorization_mode).to be(:allow_authorized)
        end
      end

      it 'normalizes and validates authorization_mode via merge!' do
        expect { @config.merge!(authorization_mode: :whitelist) }.to output(/deprecated/).to_stderr
        expect(@config.authorization_mode).to be(:allow_authorized)

        @config.merge!('authorization_mode' => 'allow_all')
        expect(@config.authorization_mode).to be(:allow_all)

        @config.merge!('authorization_mode' => 'allow_authorized')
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

      it 'normalizes authorization_mode via merge! on Config subclasses' do
        subclass = Class.new(MiniProfiler::Config)
        sub_config = subclass.default
        sub_config.merge!(authorization_mode: 'allow_authorized')
        expect(sub_config.authorization_mode).to be(:allow_authorized)
      end

      it 'fails closed if authorization_mode is not explicitly :allow_all' do
        expect(MiniProfiler::Config.new.authorization_required?).to be(true)

        [:unexpected, nil, false, 'allow_all'].each do |raw_mode|
          @config.instance_variable_set(:@authorization_mode, raw_mode)
          expect(@config.authorization_required?).to be(true)
        end
      end
    end
  end
end
