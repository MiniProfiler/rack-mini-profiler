# frozen_string_literal: true

require "rubygems"
require "bundler"
require "bundler/gem_tasks"

Bundler.setup(:default, :test)

require "rubocop/rake_task"

RuboCop::RakeTask.new

def stree_files
  ruby_files =
    `git ls-files -z -- '*.rb' '*.rake' '*.ru' '*.gemspec' Gemfile '*/Gemfile' Rakefile Guardfile`
  raise "git ls-files failed" unless $?.success?
  ruby_files.split("\0")
end

namespace :stree do
  desc "Check Ruby formatting with syntax_tree"
  task :check do
    sh "bundle", "exec", "stree", "check", *stree_files, verbose: false
  end

  desc "Format Ruby files with syntax_tree"
  task :write do
    sh "bundle", "exec", "stree", "write", *stree_files, verbose: false
  end
end

desc "Check formatting and lint"
task lint: %w[stree:check rubocop]

task default: %i[lint spec client_test]

require "rspec/core"
require "rspec/core/rake_task"
RSpec::Core::RakeTask.new(:spec) do |spec|
  pattern = ARGV[1] || "spec/**/*_spec.rb"
  excluded = "spec/support/*.rb"
  spec.pattern = FileList[pattern] - FileList[excluded]
  spec.verbose = false
  # spec.rspec_opts = ["-p"] # turns on profiling
end

# Enhance Bundler's build task so install, build:checksum and release use the
# same freshly compiled assets. Installing the packaged gem does not need Node.
task build: %i[update_asset_version normalize_gem_file_modes]

# RubyGems installs files with the modes stored in the package, so a checkout
# made under a restrictive umask (e.g. 077) would ship files that only the
# installing user can read.
task :normalize_gem_file_modes do
  Bundler::GemHelper.instance.gemspec.files.each do |path|
    mode = File.stat(path).mode & 0o7777
    File.chmod(mode | 0o444, path) if mode & 0o444 != 0o444
  end
end

Rake::Task["build"].enhance { Rake::Task["verify_gem"].invoke }

desc "Check the built gem's files are tracked by git and readable by everyone"
task :verify_gem do
  require "rubygems/package"
  require "zlib"

  spec = Bundler::GemHelper.instance.gemspec
  path = File.join("pkg", "#{spec.full_name}.gem")
  tracked = `git ls-files -z`.split("\0")
  raise "git ls-files failed" unless $?.success?

  entries = {}
  File.open(path, "rb") do |io|
    gem_tar = Gem::Package::TarReader.new(io)
    gem_tar.seek("data.tar.gz") do |data|
      Zlib::GzipReader.wrap(data) do |gz|
        files = Gem::Package::TarReader.new(gz)
        files.each { |entry| entries[entry.full_name] = entry.header.mode & 0o7777 if entry.file? }
      end
    end
  end

  errors = []
  errors << "#{path} has no files" if entries.empty?
  %w[lib/html/includes.js lib/html/includes.css lib/mini_profiler/asset_version.rb].each do |asset|
    errors << "missing #{asset}" unless entries.key?(asset)
  end
  entries.each do |name, mode|
    if mode & 0o444 != 0o444
      errors << format("%s is mode %04o; it must be world-readable", name, mode)
    end
    errors << "#{name} is not tracked by git" unless tracked.include?(name)
  end
  abort "Refusing to use #{path}:\n  #{errors.join("\n  ")}" if errors.any?
  puts "Verified #{path}: #{entries.size} files, all tracked and world-readable."
end

file "node_modules/.package-lock.json" => %w[package.json package-lock.json] do
  sh "npm", "ci", "--include=dev"
end

desc "Build and test the bundled profiler UI"
task client_test: "node_modules/.package-lock.json" do
  sh "npm", "test"
end

desc "Build the profiler UI and update its asset version"
task update_asset_version: "node_modules/.package-lock.json" do
  sh "npm", "run", "build"
end

desc "Watch the profiler UI and run the Sinatra development server"
task client_dev: "node_modules/.package-lock.json" do
  watcher = spawn("node_modules/.bin/vite", "build", "--watch")
  server =
    Bundler.with_unbundled_env do
      spawn({ "BUNDLE_GEMFILE" => "Gemfile" }, "bundle", "exec", "rackup", chdir: "website")
    end
  exited, status = Process.wait2
  abort "Client development process failed" unless status.success?
rescue Interrupt
  # Stop both processes when the developer presses Ctrl-C.
ensure
  [watcher, server].compact.each do |pid|
    next if pid == exited
    Process.kill("TERM", pid)
    Process.wait(pid)
  rescue Errno::ESRCH, Errno::ECHILD
    # The process has already shut down.
  end
end

desc "Upgrade Speedscope to the latest version"
task :speedscope_upgrade do
  require "net/http"
  require "json"
  require "tmpdir"
  require "zip"

  puts "Checking GitHub for the latest version..."
  releases_uri = URI("https://api.github.com/repos/jlfwong/speedscope/releases/latest")
  req = Net::HTTP::Get.new(releases_uri, { "Accept" => "application/vnd.github.v3+json" })
  http = Net::HTTP.new(releases_uri.hostname, releases_uri.port)
  http.use_ssl = true
  res = http.request(req)
  if res.code.to_i != 200
    puts "ERROR: GitHub responded with an unexpected status code: #{res.code.to_i}."
    exit 1
  end
  latest_release_info = JSON.parse(res.body)
  latest_version = latest_release_info["name"].sub("v", "")

  speedscope_dir = File.expand_path("./lib/html/speedscope", __dir__)
  current_version =
    File.read(File.join(speedscope_dir, "release.txt")).split("\n")[0].split("@")[-1]
  if latest_version == current_version
    puts "Speedscope is already on the latest version (#{current_version.inspect})."
    exit 1
  end
  puts "Current version is #{current_version.inspect} and latest version is: #{latest_version.inspect}"
  asset = latest_release_info["assets"].find { |ast| ast["content_type"] == "application/zip" }
  asset_id = asset && asset["id"]
  if !asset_id
    puts "ERROR: Couldn't find any zip files in the #{latest_version.inspect} release. " \
           "Maybe the maintainer forgot to add one or the content type has changed. " \
           "Please the check the releases page of the repository and/or contact the maintainer."
    exit 1
  end
  Dir.mktmpdir do |temp_dir|
    puts "Downloading zip file of latest release to #{temp_dir}..."
    download_uri =
      URI("https://api.github.com/repos/jlfwong/speedscope/releases/assets/#{asset_id}")
    req = Net::HTTP::Get.new(download_uri, { "Accept" => "application/octet-stream" })
    http = Net::HTTP.new(download_uri.hostname, download_uri.port)
    http.use_ssl = true
    res = http.request(req)
    if res.code.to_i != 302
      puts "ERROR: Expected a 302 status code from GitHub download URL but instead got #{res.code.inspect}."
      exit 1
    end
    aws_uri = URI(res["Location"])
    http = Net::HTTP.new(aws_uri.host, aws_uri.port)
    http.use_ssl = true
    request = Net::HTTP::Get.new(aws_uri)
    temp_zip_file = File.join(temp_dir, "speedscope-v#{latest_version}.zip")
    http.request(request) do |response|
      if response.code.to_i != 200
        puts "ERROR: Expected a 200 status code from download URL but instead got #{res.code.inspect}."
        exit 1
      end
      File.open(temp_zip_file, "wb") { |io| response.read_body { |chunk| io.write(chunk) } }
    end
    puts "Download completed."
    kept_files =
      File
        .read(File.join(speedscope_dir, ".kept-files"))
        .split("\n")
        .reject { |n| n.strip.start_with?("//") }
    puts "Deleting existing speedscope files..."
    Dir.foreach(speedscope_dir) do |name|
      next if name == "." || name == ".."
      next if kept_files.include?(name)
      full_path = File.join(speedscope_dir, name)
      File.delete(full_path)
      msg = "Deleted #{full_path}"
      puts msg.rjust(msg.size + 4, " ")
    end
    puts "Extracting zip files..."
    Zip::File.open(temp_zip_file) do |zip_file|
      zip_file.each do |entry|
        next if !entry.name.start_with?("speedscope/")
        next if entry.name =~ /perf-vertx-stacks/
        next if entry.name =~ /README/
        dest_path = File.join(File.dirname(speedscope_dir), entry.name)
        entry.extract(dest_path)
        msg = "Extracted #{entry.name} to #{dest_path}"
        puts msg.rjust(msg.size + 4, " ")
      end
    end
    new_version = File.read(File.join(speedscope_dir, "release.txt")).split("\n")[0].split("@")[-1]
    if new_version != latest_version
      puts "ERROR: Something went wrong. Expected the zip file to contain release #{latest_version.inspect}, " \
             "but instead it contained #{new_version.inspect}. You'll need to investigate what went wrong."
      exit 1
    end
    puts "Replacing Google Fonts stylesheet URL with the URL of the local copy in index.html..."
    index_html_content = File.read(File.join(speedscope_dir, "index.html"))
    index_html_content.sub!(
      "https://fonts.googleapis.com/css?family=Source+Code+Pro",
      "fonts/source-code-pro-regular.css",
    )
    File.write(File.join(speedscope_dir, "index.html"), index_html_content)
    puts "All done!"
  end
end
