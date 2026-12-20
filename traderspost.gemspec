# frozen_string_literal: true

require_relative 'lib/traderspost/version'

Gem::Specification.new do |s|
  s.name = 'traderspost'
  s.version = TradersPost::VERSION
  s.platform = Gem::Platform::RUBY
  s.authors = ['TradersPost']
  s.email = ['support@traderspost.io']
  s.homepage = 'https://github.com/TradersPost/traderspost-ruby'
  s.summary = 'Ruby client for the TradersPost API'
  s.description = 'Ruby client for the TradersPost API: strategies, subscriptions, orders and positions, with retries and idempotency keys built in.'
  s.license = 'Apache-2.0'
  s.required_ruby_version = '>= 3.1'

  s.metadata = {
    'homepage_uri' => s.homepage,
    'source_code_uri' => 'https://github.com/TradersPost/traderspost-ruby',
    'changelog_uri' => 'https://github.com/TradersPost/traderspost-ruby/releases',
    'documentation_uri' => 'https://docs.traderspost.io',
    'bug_tracker_uri' => 'https://github.com/TradersPost/traderspost-ruby/issues',
    'rubygems_mfa_required' => 'true'
  }

  s.add_runtime_dependency 'typhoeus', '~> 1.0', '>= 1.0.1'
  # A gem cannot declare an optional dependency: `client.stream` needs this one, which a REST-only program never loads. The README and the
  # error `client.stream` raises name the Gemfile line to add.
  s.requirements << "websocket-driver ~> 0.7 (optional, only for client.stream: gem 'websocket-driver', '~> 0.7')"

  s.files = Dir.glob('lib/**/*.rb').sort + %w[LICENSE README.md]
  s.require_paths = ['lib']
end
