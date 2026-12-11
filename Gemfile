# frozen_string_literal: true

source 'http://rubygems.org'
ruby '>= 2.7.0'

gemspec

if ENV["CI"]
  gem "rack", "~> #{ENV['RACK_VERSION']}"
end

group :test do
  gem 'codecov', require: false
  gem 'stackprof', require: false
  gem 'memory_profiler', require: false
end

group :pg_integration, optional: true do
  gem 'pg', '>= 1.6', require: false
end

group :development do
  gem 'guard', platforms: [:mri_22, :mri_23]
  gem 'guard-rspec', platforms: [:mri_22, :mri_23]
  gem 'rubocop', '>=0.77.0', require: false
  gem 'puma'
  gem 'byebug'
  gem 'sinatra'
end
