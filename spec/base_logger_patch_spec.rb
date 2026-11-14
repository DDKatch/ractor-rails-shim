# frozen_string_literal: true

# Specs for the Base.logger subscriber patch (patches/base_logger.rb). The
# per-concern LogSubscriber subclasses read `XxxBase.logger` (class_attribute,
# delegate -> config.logger, or cattr/mattr -> @@logger) — in a frozen :ractor
# graph those resolve to the frozen no-op BroadcastLogger (or nil), so
# worker-side "Completed 200" / AR SQL / enqueue lines vanish. The patch
# overrides each Base singleton reader/writer: main keeps the original
# machinery (called DIRECTLY — the override replaces the original in the same
# singleton class, so there is no `super`), workers get the live per-worker
# Rails.logger.
#
# Run: bundle exec ruby -Ilib -Ispec spec/base_logger_patch_spec.rb

require "minitest/autorun"
require_relative "../lib/ractor_rails_shim/patches"

# Worker-referenced sentinels must be SHAREABLE constants (workers can't read
# non-shareable constants).
RRS_SPEC_WORKER_LOGGER = "worker-logger-sentinel"
RRS_SPEC_WRITE_LOGGER = "written-logger-sentinel"

class BaseLoggerPatchSpec < Minitest::Spec
  MAIN_SENTINEL = "main-logger-sentinel"

  def setup
    RactorRailsShim.instance_variable_set(:@base_logger_done, {})
  end

  def teardown
    RactorRailsShim.instance_variable_set(:@base_logger_done, {})
    # Main-thread IES slots OUTLIVE the fake constants — clear them so the
    # next test's fresh fixture isn't shadowed by a stale IES value.
    %i[
      ractor_rails_shim_ar_base_logger
      ractor_rails_shim_av_base_logger
      ractor_rails_shim_ac_base_logger
      ractor_rails_shim_am_base_logger
      ractor_rails_shim_aj_base_logger
      ractor_rails_shim_as_module_logger
    ].each { |key| RactorRailsShim::Storage::IES.delete(key) }
    @installed_root_names&.each do |name|
      ::Object.__send__(:remove_const, name) if ::Object.const_defined?(name, false)
    end
    if @installed_rails
      ::Object.__send__(:remove_const, :Rails) if ::Object.const_defined?(:Rails, false)
    end
    @installed_root_names = nil
    @installed_rails = nil
  end

  # --- fake builders -------------------------------------------------------

  # class_attribute-shaped stand-in: private namespaced reader/writer on the
  # singleton (the shim's class_attribute patch defines these by string eval).
  # Returns a root module holding :Base and a :Sub subclass.
  def fake_class_attr_root
    base = Class.new do
      @class_attr_logger = MAIN_SENTINEL
      class << self
        private

        def __class_attr_logger
          @class_attr_logger
        end

        def __class_attr_logger=(val)
          @class_attr_logger = val
        end
      end
    end
    sub = Class.new(base)
    wrap_root(base, sub)
  end

  # delegate-shaped stand-in: `logger` reads `config.logger` (the
  # AbstractController::Logger delegate shape).
  def fake_delegate_root
    base = Class.new do
      @config = Class.new do
        class << self
          attr_accessor :logger
        end
      end
      @config.logger = MAIN_SENTINEL
      class << self
        private

        attr_reader :config
      end
    end
    sub = Class.new(base)
    wrap_root(base, sub)
  end

  # cattr/mattr-shaped stand-in: `@@logger` class variable.
  def fake_class_var_root
    base = Class.new
    base.class_variable_set(:@@logger, MAIN_SENTINEL)
    sub = Class.new(base)
    wrap_root(base, sub)
  end

  # delegate-shaped stand-in WITH the instance-level delegate shape: the
  # instance `config` reads the class's @config (AbstractController::Logger
  # defines both class- and instance-level delegates in its included block).
  # The instance `logger`/`logger=` themselves are NOT defined here — the
  # patch under test adds them (it replaces the delegate-generated methods).
  def fake_delegate_instance_root
    base = Class.new do
      @config = Class.new do
        class << self
          attr_accessor :logger
        end
      end
      @config.logger = MAIN_SENTINEL
      class << self
        private

        attr_reader :config
      end

      def config
        self.class.instance_variable_get(:@config)
      end
    end
    sub = Class.new(base)
    wrap_root(base, sub)
  end

  # mattr-on-module-shaped stand-in (ActiveStorage.logger) — the root itself
  # holds the class variable.
  def fake_module_logger_root
    root = Module.new
    root.class_variable_set(:@@logger, MAIN_SENTINEL)
    root
  end

  def wrap_root(base, sub)
    root = Module.new
    root.const_set(:Base, base)
    root.const_set(:Sub, sub)
    root
  end

  # Defines the fake const tree, runs the install, yields [Base, Sub] (Sub is
  # nil for the module-logger target). `shareable:` deep-freezes the fakes for
  # worker tests.
  def with_fake_target(root_name, builder, shareable: false)
    root = builder.call
    if shareable
      target = (root_name == :ActiveStorage) ? root : root.const_get(:Base)
      Ractor.make_shareable(target) rescue nil
      Ractor.make_shareable(root) rescue nil
    end
    ::Object.const_set(root_name, root)
    (@installed_root_names ||= []) << root_name
    RactorRailsShim._install_base_logger_patch
    if root_name == :ActiveStorage
      yield root, nil
    else
      yield root.const_get(:Base), root.const_get(:Sub)
    end
  end

  # Fake ::Rails whose logger answers from any Ractor: a plain def (no
  # define_method block — those are uncallable cross-Ractor) returning a
  # shareable constant.
  def with_fake_rails
    @installed_rails = true
    rails = Module.new
    ::Object.const_set(:Rails, rails)
    rails.singleton_class.module_eval <<~RUBY, __FILE__, __LINE__ + 1
      def logger
        ::RRS_SPEC_WORKER_LOGGER
      end
    RUBY
    yield
  end

  # --- dispatch behavior ---------------------------------------------------

  def test_install_without_constants_is_a_noop_and_does_not_raise
    RactorRailsShim._install_base_logger_patch
    assert_empty RactorRailsShim.instance_variable_get(:@base_logger_done)
  end

  def test_install_is_idempotent_per_target
    with_fake_target(:ActiveRecord, method(:fake_class_attr_root)) do
      done = RactorRailsShim.instance_variable_get(:@base_logger_done)
      assert done[:ractor_rails_shim_ar_base_logger]
      RactorRailsShim._install_base_logger_patch
      assert_equal [:ractor_rails_shim_ar_base_logger], done.keys
    end
  end

  def test_register_patch_is_registered_in_version_policy
    RactorRailsShim._install_base_logger_patch
    assert RactorRailsShim::VersionPolicy::PATCH_VERSIONS.key?(:base_logger)
  end

  # --- class_attr strategy (ActiveRecord::Base / ActionView::Base) ---------

  def test_class_attr_main_read_keeps_machinery
    with_fake_target(:ActiveRecord, method(:fake_class_attr_root)) do |base, _sub|
      assert_equal MAIN_SENTINEL, base.logger
    end
  end

  def test_class_attr_main_write_goes_to_machinery
    with_fake_target(:ActiveRecord, method(:fake_class_attr_root)) do |base, _sub|
      base.logger = RRS_SPEC_WRITE_LOGGER
      assert_equal RRS_SPEC_WRITE_LOGGER, base.instance_variable_get(:@class_attr_logger)
      assert_equal RRS_SPEC_WRITE_LOGGER, base.logger
    end
  end

  def test_class_attr_subclass_read_walker_respects_subclass_override
    # class_attribute semantics: a subclass that writes its own value shadows
    # the base. The override's main branch must route through the namespaced
    # machinery so the per-subclass value still wins.
    with_fake_target(:ActiveRecord, method(:fake_class_attr_root)) do |base, sub|
      skip "no subclass fixture" unless sub
      sub.__send__(:__class_attr_logger=, RRS_SPEC_WRITE_LOGGER)
      assert_equal RRS_SPEC_WRITE_LOGGER, sub.logger
      assert_equal MAIN_SENTINEL, base.logger
    end
  end

  def test_class_attr_worker_read_resolves_rails_logger
    with_fake_target(:ActiveRecord, method(:fake_class_attr_root), shareable: true) do |base, _sub|
      with_fake_rails do
        read_src = Ractor.make_shareable("::ActiveRecord::Base.logger")
        assert_equal RRS_SPEC_WORKER_LOGGER, Ractor.new(read_src) { |src| eval(src) }.value
      end
    end
  end

  def test_class_attr_worker_write_round_trips_per_worker
    with_fake_target(:ActiveRecord, method(:fake_class_attr_root), shareable: true) do |base, _sub|
      with_fake_rails do
        write_src = Ractor.make_shareable(<<~RUBY)
          ::ActiveRecord::Base.logger = ::RRS_SPEC_WRITE_LOGGER
          ::ActiveRecord::Base.logger
        RUBY
        assert_equal RRS_SPEC_WRITE_LOGGER, Ractor.new(write_src) { |src| eval(src) }.value
        # main never saw the worker write
        assert_equal MAIN_SENTINEL, base.logger
      end
    end
  end

  # --- delegate strategy (ActionController::Base / ActionMailer::Base) -----

  def test_delegate_main_read_keeps_config_logger
    with_fake_target(:ActionController, method(:fake_delegate_root)) do |base, _sub|
      assert_equal MAIN_SENTINEL, base.logger
    end
  end

  def test_delegate_main_write_goes_to_config
    with_fake_target(:ActionController, method(:fake_delegate_root)) do |base, _sub|
      base.logger = RRS_SPEC_WRITE_LOGGER
      assert_equal RRS_SPEC_WRITE_LOGGER, base.instance_variable_get(:@config).logger
      assert_equal RRS_SPEC_WRITE_LOGGER, base.logger
    end
  end

  def test_delegate_worker_read_resolves_rails_logger
    with_fake_target(:ActionController, method(:fake_delegate_root), shareable: true) do |base, _sub|
      with_fake_rails do
        read_src = Ractor.make_shareable("::ActionController::Base.logger")
        assert_equal RRS_SPEC_WORKER_LOGGER, Ractor.new(read_src) { |src| eval(src) }.value
      end
    end
  end

  # --- instance-level delegate (AbstractController::Logger included block) --
  # The instance reader/writer bypass the class-level override (they call
  # config.logger directly), so worker-side config reads used to hit the
  # frozen tagged main logger and TaggedLogging::Formatter#tag_stack's lazy
  # @thread_key assignment raised FrozenError.

  def test_delegate_instance_main_read_keeps_config_logger
    with_fake_target(:ActionController, method(:fake_delegate_instance_root)) do |base, _sub|
      assert_equal MAIN_SENTINEL, base.new.logger
    end
  end

  def test_delegate_instance_main_write_goes_to_config
    with_fake_target(:ActionController, method(:fake_delegate_instance_root)) do |base, _sub|
      base.new.logger = RRS_SPEC_WRITE_LOGGER
      assert_equal RRS_SPEC_WRITE_LOGGER, base.instance_variable_get(:@config).logger
      assert_equal RRS_SPEC_WRITE_LOGGER, base.new.logger
    end
  end

  def test_delegate_instance_worker_read_resolves_rails_logger
    with_fake_target(:ActionController, method(:fake_delegate_instance_root), shareable: true) do |base, _sub|
      with_fake_rails do
        read_src = Ractor.make_shareable("::ActionController::Base.new.logger")
        assert_equal RRS_SPEC_WORKER_LOGGER, Ractor.new(read_src) { |src| eval(src) }.value
      end
    end
  end

  # --- class_var strategy (ActiveJob::Base / ActiveStorage) ----------------

  def test_class_var_main_read_keeps_class_variable
    with_fake_target(:ActiveJob, method(:fake_class_var_root)) do |base, _sub|
      assert_equal MAIN_SENTINEL, base.logger
    end
  end

  def test_class_var_main_write_goes_to_class_variable
    with_fake_target(:ActiveJob, method(:fake_class_var_root)) do |base, _sub|
      base.logger = RRS_SPEC_WRITE_LOGGER
      assert_equal RRS_SPEC_WRITE_LOGGER, base.class_variable_get(:@@logger)
      assert_equal RRS_SPEC_WRITE_LOGGER, base.logger
    end
  end

  def test_class_var_worker_read_resolves_rails_logger
    with_fake_target(:ActiveJob, method(:fake_class_var_root), shareable: true) do |base, _sub|
      with_fake_rails do
        read_src = Ractor.make_shareable("::ActiveJob::Base.logger")
        assert_equal RRS_SPEC_WORKER_LOGGER, Ractor.new(read_src) { |src| eval(src) }.value
      end
    end
  end

  def test_module_logger_worker_read_resolves_rails_logger
    with_fake_target(:ActiveStorage, method(:fake_module_logger_root), shareable: true) do |root, _|
      with_fake_rails do
        read_src = Ractor.make_shareable("::ActiveStorage.logger")
        assert_equal RRS_SPEC_WORKER_LOGGER, Ractor.new(read_src) { |src| eval(src) }.value
      end
    end
  end

  # --- per-worker caching --------------------------------------------------

  def test_worker_reads_cache_one_instance_per_worker
    with_fake_target(:ActiveRecord, method(:fake_class_attr_root), shareable: true) do |_base, _sub|
      with_fake_rails do
        probe_src = Ractor.make_shareable(<<~RUBY)
          first = ::ActiveRecord::Base.logger
          second = ::ActiveRecord::Base.logger
          first.equal?(second)
        RUBY
        assert_equal true, Ractor.new(probe_src) { |src| eval(src) }.value
      end
    end
  end
end
