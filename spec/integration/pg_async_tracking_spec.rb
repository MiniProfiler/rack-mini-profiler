# frozen_string_literal: true

require "open3"
require "rbconfig"

RSpec.describe "PostgreSQL async SQL tracking" do
  if (patch = ENV["RACK_MINI_PROFILER_PG_TEST_WORKER"])
    require "prepend_pg_patch" if patch == "prepend"
    require_relative "../fixtures/pg_async_tracking_examples"
    include_examples ENV.fetch(
                       "RACK_MINI_PROFILER_PG_TEST_EXAMPLES",
                       "async SQL profiling with ruby-pg",
                     )
  else
    groups = [
      "async SQL profiling with ruby-pg",
      "async SQL profiling with a pre-existing prepend",
      "async SQL profiling with a pre-existing pipeline",
    ]
    %w[alias_method prepend]
      .product(groups)
      .each do |mode, group|
        it "works with the #{mode} patch: #{group}" do
          if ENV["RACK_MINI_PROFILER_PG_TEST_URL"].to_s.empty?
            skip "Set RACK_MINI_PROFILER_PG_TEST_URL and enable the pg_integration Bundler group"
          end

          # Keep each pre-load scenario in its own subprocess, and bypass .rspec
          # so the worker can observe unpatched pg before loading rack-mini-profiler.
          env = {
            "RACK_MINI_PROFILER_PG_TEST_WORKER" => mode,
            "RACK_MINI_PROFILER_PG_TEST_EXAMPLES" => group,
            "RACK_MINI_PROFILER_PATCH" => "pg",
            "SPEC_OPTS" => nil,
          }
          output, status =
            Open3.capture2e(
              env,
              RbConfig.ruby,
              "-Ilib",
              "-S",
              "rspec",
              "--options",
              File::NULL,
              "--format",
              "documentation",
              __FILE__,
              chdir: File.expand_path("../..", __dir__),
            )
          expect(status.success?).to eq(true), output
        end
      end
  end
end
