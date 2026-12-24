# frozen_string_literal: true

require_relative 'lib/traderspost/version'

Gem::Specification.new do |s|
  s.name = 'traderspost'
  s.version = TradersPost::VERSION
  s.platform = Gem::Platform::RUBY
  s.authors = ['TradersPost']
  s.email = ['support@traderspost.io']
  s.homepage = 'https://github.com/TradersPost/traderspost-ruby-sdk'
  s.summary = 'Ruby client for the TradersPost API'
  s.description = 'The TradersPost API client for Ruby.'
  s.license = 'Apache-2.0'
  s.required_ruby_version = '>= 3.1'

  s.metadata = {
    'homepage_uri' => s.homepage,
    'changelog_uri' => 'https://github.com/TradersPost/traderspost-ruby-sdk/releases',
    'documentation_uri' => 'https://docs.traderspost.io',
    'bug_tracker_uri' => 'https://github.com/TradersPost/traderspost-ruby-sdk/issues',
    'rubygems_mfa_required' => 'true'
  }

  # Bundled gems since Ruby 3.4 and 3.5: under Bundler they are loadable only when declared.
  s.add_runtime_dependency 'bigdecimal', '>= 3.0', '< 5'
  # 1.4.0 cannot be required: it ships without its version file.
  s.add_runtime_dependency 'logger', '>= 1.4.1', '< 3'
  s.add_runtime_dependency 'typhoeus', '~> 1.0', '>= 1.0.1'
  # A gem cannot declare an optional dependency: `client.stream` needs this one, which a REST-only program never loads. The README and the
  # error `client.stream` raises name the Gemfile line to add.
  s.requirements << "websocket-driver ~> 0.7 (optional, only for client.stream: gem 'websocket-driver', '~> 0.7')"

  s.files = Dir.glob('lib/**/*.rb').sort + %w[LICENSE README.md]
  s.require_paths = ['lib']
end
