# frozen_string_literal: true

require 'rack/mock'

describe Rack::MiniProfiler, '#inject_profiler' do
  before do
    described_class.reset_config
    described_class.config.storage_failure = ->(error) { raise error }
  end

  after { described_class.reset_config }

  let(:html) { ['<base href="https://other.example/">', '<body></body>'] }
  let(:version) { described_class::ASSET_VERSION }

  def profile_script(env = {})
    profiler = described_class.new(lambda do |_env|
      [200, { Rack::CONTENT_TYPE => 'text/html' }, html.map(&:dup)]
    end)
    response = Rack::MockRequest.new(profiler).get('https://app.example:8443/page', env)
    response.body.scan(/([a-z-]+)="([^"]*)"/).to_h
  end

  it 'qualifies the script, stylesheet and API path even when the base tag spans fragments' do
    html.replace(['<head><Ba', 'Se href="//other.example/"></head>', '<body></body>'])
    described_class.config.base_url_path = '/tools/mp/'
    described_class.config.content_security_policy_nonce = 'nonce123'
    path = 'https://app.example:8443/mounted/tools/mp/'
    expect(profile_script('SCRIPT_NAME' => '/mounted')).to include(
      'src' => "#{path}includes.js?v=#{version}",
      'data-css-url' => "#{path}includes.css?v=#{version}",
      'data-path' => path,
      'nonce' => 'nonce123'
    )
  end

  it 'keeps root-relative URLs on ordinary pages' do
    html.replace(['<body></body>'])
    expect(profile_script['data-path']).to eq('/mini-profiler-resources/')
  end

  it 'respects asset hosts but resolves root-relative assets and results on the application origin' do
    assets_url = lambda do |name, _version, _env|
      name.end_with?('.js') ? 'https://cdn.example/mp.js' : '/assets/mp.css'
    end
    described_class.config.merge!(assets_url: assets_url)
    expect(profile_script).to include(
      'src' => 'https://cdn.example/mp.js',
      'data-css-url' => 'https://app.example:8443/assets/mp.css',
      'data-path' => 'https://app.example:8443/mini-profiler-resources/'
    )
  end

  it 'uses forwarded URLs only behind a trusted proxy' do
    headers = { 'HTTP_X_FORWARDED_HOST' => 'public.example', 'HTTP_X_FORWARDED_PROTO' => 'https' }
    expect(profile_script(headers.merge('REMOTE_ADDR' => '127.0.0.1'))['data-path']).to eq('https://public.example/mini-profiler-resources/')
    expect(profile_script(headers.merge('REMOTE_ADDR' => '203.0.113.1'))['data-path']).to eq('https://app.example:8443/mini-profiler-resources/')
  end

  it 'does not interpolate an invalid Host header into the script' do
    script = profile_script('HTTP_HOST' => 'bad.example" onload="alert(1)')
    expect(script).not_to have_key('onload')
    expect(script['src']).to be_nil.or start_with('https://app.example:8443/')
  end
end
