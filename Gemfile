# frozen_string_literal: true

source "https://rubygems.org"
ruby ">= 3.3.0"

gemspec

gem "rack", "~> #{ENV["RACK_VERSION"]}" if ENV["CI"]

group :test do
  gem "codecov", require: false
  gem "stackprof", require: false
  gem "memory_profiler", require: false
end

group :pg_integration, optional: true do
  gem "pg", ">= 1.6", require: false
end

group :development do
  gem "guard", platforms: %i[mri_22 mri_23]
  gem "guard-rspec", platforms: %i[mri_22 mri_23]
  gem "rubocop", "1.93.0", require: false
  gem "syntax_tree", "6.3.0", require: false
  gem "puma"
  gem "byebug"
  gem "sinatra"
end
