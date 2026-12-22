# frozen_string_literal: true

# How the gem is loaded and how the generated models read what they are given. No network. Run: ruby -w -I lib -I contract_tests contract_tests/load_test.rb
require 'minitest/autorun'
require 'rbconfig'
require 'time'
require 'traderspost'

# The directories the gem is loaded from: lib, and in a checkout the generated code beside it.
INCLUDES = $LOAD_PATH.select { |dir| File.exist?(File.join(dir, 'traderspost.rb')) || File.directory?(File.join(dir, 'traderspost/models')) }.freeze

class LoadTest < Minitest::Test
  # The classes and modules of the generated models and API classes: what `require 'traderspost'` defined before it autoloaded them.
  def self.generated_constants
    INCLUDES.flat_map { |dir| Dir[File.join(dir, 'traderspost/{models,api}/*.rb')] }.flat_map do |file|
      File.read(file).scan(/^  (?:class|module) (\w+)/).flatten.first(1)
    end.sort
  end

  GENERATED = generated_constants.freeze
  PLUMBING = /(?:Api|Outcome|Written|Previewed)\z/.freeze

  def test_every_generated_constant_is_registered_and_resolves
    refute_empty GENERATED

    GENERATED.each do |name|
      assert TradersPost.const_defined?(name, false), "#{name} is not defined"
      assert_kind_of Module, TradersPost.const_get(name, false)
      assert_equal "TradersPost::#{name}", TradersPost.const_get(name, false).name
    end
  end

  def test_the_public_constants_are_the_generated_models_and_none_of_the_plumbing
    public_models = GENERATED.grep_v(PLUMBING).map(&:to_sym)

    assert_empty public_models - TradersPost.constants
    assert_empty TradersPost.constants & GENERATED.grep(PLUMBING).map(&:to_sym)
  end

  def test_nothing_generated_is_loaded_until_it_is_used
    script = <<~RUBY
      require 'traderspost'
      names = #{GENERATED.inspect}
      puts names.reject { |name| TradersPost.autoload?(name) }.inspect
      TradersPost.const_get(:Order)
      puts TradersPost.autoload?(:Order).inspect
    RUBY
    out = IO.popen([RbConfig.ruby, '-w', *INCLUDES.flat_map { |dir| ['-I', dir] }, '-e', script], err: %i[child out], &:read).lines.map(&:strip)

    # models_ext.rb reopens Signal, which loads it; every other one waits.
    assert_equal '["Signal"]', out.first, out.join("\n")
    assert_equal 'nil', out.last
  end

  def test_threads_resolving_the_same_constant_get_the_same_class
    script = <<~RUBY
      require 'traderspost'
      classes = 8.times.map { Thread.new { TradersPost.const_get(:Position) } }.map(&:value)
      puts classes.uniq.size
    RUBY

    assert_equal '1', IO.popen([RbConfig.ruby, '-w', *INCLUDES.flat_map { |dir| ['-I', dir] }, '-e', script], err: %i[child out], &:read).strip
  end

  # Ruby's bundled gems are not on the load path under Bundler unless a gem declares them.
  def test_the_gemspec_declares_every_bundled_gem_the_library_requires
    path = File.expand_path('../traderspost.gemspec', __dir__)
    skip 'no gemspec beside the tests' unless File.exist?(path)

    declared = File.read(path).scan(/add_runtime_dependency '([^']+)'/).flatten

    assert_empty %w[bigdecimal logger typhoeus] - declared
  end

  # The models read a timestamp with Time.iso8601 and fall back to Time.parse for what is not ISO 8601, the same value either way.
  def model_base
    TradersPost.const_get(:ApiModelBase)
  end

  def test_timestamps_equal_what_time_parse_reads
    [
      '2026-12-01T10:00:01Z',
      '2026-12-01T10:00:01+02:00',
      '2026-12-01T10:00:01-05:30',
      '2026-12-01T10:00:01.123456Z',
      '2026-12-01T10:00:01.5+01:00'
    ].each do |text|
      read = model_base._deserialize('Time', text)

      assert_equal Time.parse(text), read, text
      assert_equal Time.parse(text).subsec, read.subsec, text
      assert_equal Time.parse(text).utc_offset, read.utc_offset, text
    end
  end

  def test_a_timestamp_that_is_not_iso_8601_falls_back_to_time_parse
    ['2026-12-01 10:00:01 UTC', 'Dec 1 2026 10:00', '2026-12-01'].each do |text|
      assert_equal Time.parse(text), model_base._deserialize('Time', text), text
    end
  end

  def test_text_that_is_no_time_at_all_still_raises
    assert_raises(ArgumentError) { model_base._deserialize('Time', 'not a time') }
  end
end
