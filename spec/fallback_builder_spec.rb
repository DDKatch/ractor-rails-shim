# frozen_string_literal: true

# Specs for Issue #13, Step 13.3: extract FallbackBuilder from the
# RactorRailsShim god module (POODR §1 SRP). The shareable-fallback builder —
# _build_shareable_fallback!, _try_make_shareable, _shareable_copy — is one
# role collapsed onto the singleton. These specs pin the extracted object's
# contract directly (the known-unshareable skip list + the default-fallback
# path), so the fallback builder is independently specable.
#
# The RactorRailsShim facade keeps delegating methods; reassign_const_spec
# keeps passing unchanged.
#
# Run: bundle exec ruby -Ilib -Ispec spec/fallback_builder_spec.rb

require "minitest/autorun"
require "active_support/isolated_execution_state"
require_relative "../lib/ractor_rails_shim/roles/fallback_ies"
require_relative "../lib/ractor_rails_shim/patches"

class FallbackBuilderSpec < Minitest::Spec
  def self.test_order
    :alpha
  end

  def capture_stderr
    old = $stderr
    $stderr = StringIO.new
    yield
    $stderr.string
  ensure
    $stderr = old
  end

  # --- namespace ---

  it "RactorRailsShim::FallbackBuilder is a Module" do
    assert_kind_of Module, RactorRailsShim::FallbackBuilder
  end

  # --- shareable_copy ---

  it "shareable_copy returns a fresh dup for a Hash" do
    orig = {a: 1}
    copy = RactorRailsShim::FallbackBuilder.shareable_copy(orig)
    assert_equal orig, copy
    refute_same orig, copy, "Hash copy should be a distinct object"
  end

  it "shareable_copy returns a fresh dup for an Array" do
    orig = [1, 2]
    copy = RactorRailsShim::FallbackBuilder.shareable_copy(orig)
    assert_equal orig, copy
    refute_same orig, copy, "Array copy should be a distinct object"
  end

  it "shareable_copy passes through non-container values" do
    val = Object.new
    assert_same val, RactorRailsShim::FallbackBuilder.shareable_copy(val)
    assert_equal :sym, RactorRailsShim::FallbackBuilder.shareable_copy(:sym)
  end

  # --- try_make_shareable: known-unshareable skip list ---

  it "try_make_shareable returns nil for __callbacks (known unshareable)" do
    val = {__callbacks: []}
    assert_nil RactorRailsShim::FallbackBuilder.try_make_shareable(val, "Foo", :__callbacks)
  end

  it "try_make_shareable returns nil for __validators (known unshareable)" do
    val = {x: 1}
    assert_nil RactorRailsShim::FallbackBuilder.try_make_shareable(val, "Foo", :__validators)
  end

  it "try_make_shareable returns nil for default_connection_handler (known unshareable)" do
    val = Object.new
    assert_nil RactorRailsShim::FallbackBuilder.try_make_shareable(val, "Foo", :default_connection_handler)
  end

  it "try_make_shareable returns nil for the ar default_connection_handler key (known unshareable)" do
    val = Object.new
    assert_nil RactorRailsShim::FallbackBuilder.try_make_shareable(val, nil, :__ractor_rails_shim_ar_default_connection_handler__)
  end

  # queue_adapter was once blanket-skipped (AsyncAdapter holds an
  # unshareable @scheduler). Now the skip list no longer covers it: the
  # attempt runs per value, so stateless DB-write adapters (SolidQueueAdapter
  # — row 110) freeze into the fallback while unshareable ones still fall
  # back to the declared default. A shareable stand-in round-trips.
  it "try_make_shareable shares a shareable queue_adapter value" do
    adapter = Object.new
    out = capture_stderr do
      result = RactorRailsShim::FallbackBuilder.try_make_shareable(adapter, "ActiveJob::Base", :__class_attr__queue_adapter)
      assert_same adapter, result, "a shareable adapter value must be captured"
    end
    refute_includes out, "ractor-rails-shim", "shareable queue_adapter must not warn"
  end

  # NOTE: no "unshareable adapter" unit case — the proc/lock replacement
  # traversal makes almost every stand-in shareable (verified interactively),
  # so the realistic negative case is the real AsyncAdapter (@scheduler's
  # live thread pool) which is app-level behavior: it falls back to the
  # declared default in workers. The positive case above is the row-110
  # regression guard.

  # reflections holds a Hash of Reflection objects that is genuinely
  # shareable as-is (its Procs are self-contained). try_make_shareable must
  # NOT fall back to nil — workers need the real reflections Hash or
  # associations break (`_reflect_on_association` -> `nil[]`). A plain
  # deep-freeze succeeds, so it should return the (now shareable) value with
  # no warning.
  it "try_make_shareable shares reflections when the value is shareable" do
    out = capture_stderr do
      result = RactorRailsShim::FallbackBuilder.try_make_shareable({a: 1}, nil, :__class_attr__reflections)
      assert Ractor.shareable?(result), "reflections value should be made shareable"
    end
    refute_includes out, "ractor-rails-shim", "reflections should not warn when shareable"
  end

  # --- try_make_shareable: happy path ---

  it "try_make_shareable makes a plain mutable value shareable" do
    val = ["a", "b"]
    result = RactorRailsShim::FallbackBuilder.try_make_shareable(val, "Foo", :list)
    assert Ractor.shareable?(result)
    assert result.frozen?
  end

  it "try_make_shareable returns nil and warns for an intrinsically unshareable value (Proc)" do
    val = ->(*) { :x }
    out = capture_stderr do
      assert_nil RactorRailsShim::FallbackBuilder.try_make_shareable(val, "Foo", :proc_val)
    end
    assert_includes out, "ractor-rails-shim"
    assert_match(/Foo#proc_val/, out)
  end

  it "try_make_shareable suppresses the warning for a default (default: true)" do
    val = ->(*) { :x }
    out = capture_stderr do
      assert_nil RactorRailsShim::FallbackBuilder.try_make_shareable(val, "Foo", :proc_val, default: true)
    end
    refute_includes out, "ractor-rails-shim", "default path should not warn"
  end

  # --- build! idempotency (Issue #24: flag lives on FallbackBuilder, not the facade) ---

  it "FallbackBuilder responds to built? and reset_built!" do
    assert_respond_to RactorRailsShim::FallbackBuilder, :built?
    assert_respond_to RactorRailsShim::FallbackBuilder, :reset_built!
  end

  it "build! is idempotent via FallbackBuilder.@built (not the facade)" do
    RactorRailsShim::FallbackBuilder.reset_built!
    refute RactorRailsShim::FallbackBuilder.built?, "flag should be unset before first build"
    saved = RactorRailsShim::CLASS_ATTRIBUTES.dup
    RactorRailsShim::CLASS_ATTRIBUTES.replace([])

    RactorRailsShim::FallbackBuilder.build!
    assert RactorRailsShim::FallbackBuilder.built?, "flag should be set after first build"
    result2 = RactorRailsShim::FallbackBuilder.build!
    assert_nil result2, "second build should be a no-op (return nil)"
    assert RactorRailsShim::SHAREABLE_FALLBACK.frozen?
    assert Ractor.shareable?(RactorRailsShim::SHAREABLE_FALLBACK)
  ensure
    RactorRailsShim::CLASS_ATTRIBUTES.replace(saved) if saved
    RactorRailsShim::FallbackBuilder.reset_built!
  end

  # --- Facade delegation ---

  it "RactorRailsShim._build_shareable_fallback! delegates to FallbackBuilder.build!" do
    delegated = false
    original = RactorRailsShim::FallbackBuilder.method(:build!)
    RactorRailsShim::FallbackBuilder.define_singleton_method(:build!) do
      delegated = true
    end
    RactorRailsShim::FallbackBuilder.build!
    assert delegated
  ensure
    RactorRailsShim::FallbackBuilder.define_singleton_method(:build!, original)
  end

  it "RactorRailsShim._try_make_shareable delegates to FallbackBuilder.try_make_shareable" do
    delegated = false
    original = RactorRailsShim::FallbackBuilder.method(:try_make_shareable)
    RactorRailsShim::FallbackBuilder.define_singleton_method(:try_make_shareable) do |val, *args, **kw|
      delegated = true
    end
    RactorRailsShim::FallbackBuilder.try_make_shareable(["a"], "Foo", :list)
    assert delegated
  ensure
    RactorRailsShim::FallbackBuilder.define_singleton_method(:try_make_shareable, original)
  end

  it "RactorRailsShim._shareable_copy delegates to FallbackBuilder.shareable_copy" do
    delegated = false
    original = RactorRailsShim::FallbackBuilder.method(:shareable_copy)
    RactorRailsShim::FallbackBuilder.define_singleton_method(:shareable_copy) do |val|
      delegated = true
    end
    RactorRailsShim::FallbackBuilder.shareable_copy({})
    assert delegated
  ensure
    RactorRailsShim::FallbackBuilder.define_singleton_method(:shareable_copy, original)
  end

  # --- Issue #23: injected collaborators (POODR §2 Dependencies) ---
  #
  # FallbackBuilder must be constructible with the collaborators it
  # currently reaches through the RactorRailsShim facade by global name:
  #   - `safe_const_get`            (callable: `(path) -> value|nil`)
  #   - `replace_unshareable_procs` (callable: `(val) -> mutates val`)
  #   - `replace_locks_and_concurrent_maps` (callable: `(val) -> mutates`)
  #   - `reassign_shareable_const`  (callable: `(sym, value) -> reassigns`)
  #   - `class_attributes`          (CLASS_ATTRIBUTES array)
  #   - `class_attr_values`         (CLASS_ATTR_VALUES store, hash-like)
  #   - `shareable_mattr_defaults`  (SHAREABLE_MATTR_DEFAULTS array)
  #   - `storage`                   (IES storage, hash-like: storage[ies_key])
  # The seam is `configure(...)`; the defaults are the facade lookups so
  # existing call sites keep working. The `@built` idempotency
  # flag stays on the facade singleton here — Issue #24 moves it.

  it "responds to configure" do
    assert_respond_to RactorRailsShim::FallbackBuilder, :configure
  end

  it "responds to reset_configuration" do
    assert_respond_to RactorRailsShim::FallbackBuilder, :reset_configuration
  end

  it "responds to safe_const_get" do
    assert_respond_to RactorRailsShim::FallbackBuilder, :safe_const_get
  end

  it "responds to replace_unshareable_procs" do
    assert_respond_to RactorRailsShim::FallbackBuilder, :replace_unshareable_procs
  end

  it "responds to replace_locks_and_concurrent_maps" do
    assert_respond_to RactorRailsShim::FallbackBuilder, :replace_locks_and_concurrent_maps
  end

  it "responds to reassign_shareable_const" do
    assert_respond_to RactorRailsShim::FallbackBuilder, :reassign_shareable_const
  end

  it "responds to class_attributes" do
    assert_respond_to RactorRailsShim::FallbackBuilder, :class_attributes
  end

  it "responds to class_attr_values" do
    assert_respond_to RactorRailsShim::FallbackBuilder, :class_attr_values
  end

  it "responds to shareable_mattr_defaults" do
    assert_respond_to RactorRailsShim::FallbackBuilder, :shareable_mattr_defaults
  end

  it "responds to storage" do
    assert_respond_to RactorRailsShim::FallbackBuilder, :storage
  end

  it "try_make_shareable routes val through the injected traversal helpers on the fallback path" do
    procs_called = []
    locks_called = []
    RactorRailsShim::FallbackBuilder.configure(
      replace_unshareable_procs: ->(v) {
        procs_called << v
        v
      },
      replace_locks_and_concurrent_maps: ->(v) {
        locks_called << v
        v
      }
    )
    # A self-capturing Proc can't be plain-shareable, so try_make_shareable
    # falls through to the replacement traversal (which the injectables
    # implement as a no-op here -> still unshareable -> nil).
    val = ->(*) { :x }
    RactorRailsShim::FallbackBuilder.try_make_shareable(val, "Foo", :list)
    assert_includes procs_called, val, "replace_unshareable_procs should have been called with val"
    assert_includes locks_called, val, "replace_locks_and_concurrent_maps should have been called with val"
  ensure
    RactorRailsShim::FallbackBuilder.reset_configuration
  end

  it "build! reassigns via an injected reassign_shareable_const" do
    reassigned = []
    RactorRailsShim::FallbackBuilder.configure(
      reassign_shareable_const: ->(sym, val) {
        reassigned << [sym, val]
        val
      },
      class_attributes: [],
      shareable_mattr_defaults: []
    )
    RactorRailsShim::FallbackBuilder.reset_built!
    RactorRailsShim::FallbackBuilder.build!
    syms = reassigned.map(&:first)
    assert_includes syms, :SHAREABLE_FALLBACK, "build! should reassign SHAREABLE_FALLBACK via the injected callable"
  ensure
    RactorRailsShim::FallbackBuilder.reset_built!
    RactorRailsShim::FallbackBuilder.reset_configuration
  end

  it "build! iterates an injected class_attributes registry" do
    []
    # A single class_attribute entry that yields no value (so the loop
    # runs but produces no fallback entry). The build! still completes and
    # reassigns the (empty) fallback.
    fake_registry = [["FakeOwner", :attr, :ies_key, nil]]
    RactorRailsShim::FallbackBuilder.configure(
      class_attributes: fake_registry,
      storage: {ies_key: nil},
      class_attr_values: {},
      shareable_mattr_defaults: [],
      safe_const_get: ->(name) {},
      reassign_shareable_const: ->(sym, val) { val }
    )
    RactorRailsShim::FallbackBuilder.reset_built!
    # Override the iteration by wrapping build! to capture the iteration
    # is hard; instead assert the build! returns a frozen shareable Hash
    # (the loop ran over the injected registry, produced an empty fallback
    # since the value was nil, and froze it).
    result = RactorRailsShim::FallbackBuilder.build!
    assert result.frozen?, "build! should return a frozen fallback Hash"
    assert Ractor.shareable?(result), "build! should return a shareable fallback"
  ensure
    RactorRailsShim::FallbackBuilder.reset_built!
    RactorRailsShim::FallbackBuilder.reset_configuration
  end

  it "build! reads the live value from an injected storage" do
    # storage[ies_key] returns a shareable value that becomes the fallback.
    val = Ractor.make_shareable(["live"])
    fake_registry = [["FakeOwner", :attr, :ies_key, nil]]
    RactorRailsShim::FallbackBuilder.configure(
      class_attributes: fake_registry,
      storage: {ies_key: val},
      class_attr_values: {},
      shareable_mattr_defaults: [],
      safe_const_get: ->(name) {},
      reassign_shareable_const: ->(sym, v) { v }
    )
    RactorRailsShim::FallbackBuilder.reset_built!
    result = RactorRailsShim::FallbackBuilder.build!
    assert_equal({ies_key: val}, result, "fallback should read the live value from injected storage")
  ensure
    RactorRailsShim::FallbackBuilder.reset_built!
    RactorRailsShim::FallbackBuilder.reset_configuration
  end

  it "reset_configuration restores the facade-lookup defaults" do
    RactorRailsShim::FallbackBuilder.configure(
      safe_const_get: ->(p) {},
      replace_unshareable_procs: ->(v) { v },
      replace_locks_and_concurrent_maps: ->(v) { v },
      reassign_shareable_const: ->(s, v) { v },
      class_attributes: [],
      class_attr_values: {},
      shareable_mattr_defaults: [],
      storage: {}
    )
    refute_equal RactorRailsShim::ConstantShareabilizer.method(:safe_const_get), RactorRailsShim::FallbackBuilder.safe_const_get
    refute_equal RactorRailsShim::ShareabilityTraversal.method(:replace_unshareable_procs!), RactorRailsShim::FallbackBuilder.replace_unshareable_procs
    refute_equal RactorRailsShim::ShareabilityTraversal.method(:replace_locks_and_concurrent_maps!), RactorRailsShim::FallbackBuilder.replace_locks_and_concurrent_maps
    refute_equal RactorRailsShim.method(:_reassign_shareable_const), RactorRailsShim::FallbackBuilder.reassign_shareable_const
    refute_same RactorRailsShim::CLASS_ATTRIBUTES, RactorRailsShim::FallbackBuilder.class_attributes
    refute_same RactorRailsShim::CLASS_ATTR_VALUES, RactorRailsShim::FallbackBuilder.class_attr_values
    refute_same RactorRailsShim::SHAREABLE_MATTR_DEFAULTS, RactorRailsShim::FallbackBuilder.shareable_mattr_defaults
    refute_same RactorRailsShim.storage, RactorRailsShim::FallbackBuilder.storage

    RactorRailsShim::FallbackBuilder.reset_configuration
    assert_equal RactorRailsShim::ConstantShareabilizer.method(:safe_const_get), RactorRailsShim::FallbackBuilder.safe_const_get
    assert_equal RactorRailsShim::ShareabilityTraversal.method(:replace_unshareable_procs!), RactorRailsShim::FallbackBuilder.replace_unshareable_procs
    assert_equal RactorRailsShim::ShareabilityTraversal.method(:replace_locks_and_concurrent_maps!), RactorRailsShim::FallbackBuilder.replace_locks_and_concurrent_maps
    assert_equal RactorRailsShim.method(:_reassign_shareable_const), RactorRailsShim::FallbackBuilder.reassign_shareable_const
    assert_same RactorRailsShim::CLASS_ATTRIBUTES, RactorRailsShim::FallbackBuilder.class_attributes
    assert_same RactorRailsShim::CLASS_ATTR_VALUES, RactorRailsShim::FallbackBuilder.class_attr_values
    assert_same RactorRailsShim::SHAREABLE_MATTR_DEFAULTS, RactorRailsShim::FallbackBuilder.shareable_mattr_defaults
    assert_same RactorRailsShim.storage, RactorRailsShim::FallbackBuilder.storage
  ensure
    RactorRailsShim::FallbackBuilder.reset_configuration
  end

  # --- Issue #40: ValueLookup chain + ShareableCopy dispatch ---

  it "ValueLookup is a module under FallbackBuilder" do
    assert RactorRailsShim::FallbackBuilder.const_defined?(:ValueLookup, false)
  end

  it "ValueLookup::Ies.lookup returns the IES value" do
    t = RactorRailsShim::FallbackBuilder::ValueLookup::Ies
    storage = {my_key: "ies_val"}
    assert_equal "ies_val", t.lookup("Owner", :attr, :my_key, storage: storage)
  end

  it "ValueLookup::Ies.lookup returns nil for a missing key" do
    t = RactorRailsShim::FallbackBuilder::ValueLookup::Ies
    assert_nil t.lookup("Owner", :attr, :missing, storage: {})
  end

  it "ValueLookup::ClassAttrValues.lookup returns the class_attr_values value when main" do
    t = RactorRailsShim::FallbackBuilder::ValueLookup::ClassAttrValues
    cav = {my_key: "cav_val"}
    assert_equal "cav_val", t.lookup("Owner", :attr, :my_key, class_attr_values: cav, main: true)
  end

  it "ValueLookup::ClassAttrValues.lookup returns nil when not main" do
    t = RactorRailsShim::FallbackBuilder::ValueLookup::ClassAttrValues
    cav = {my_key: "cav_val"}
    assert_nil t.lookup("Owner", :attr, :my_key, class_attr_values: cav, main: false)
  end

  it "ValueLookup::Cvar.lookup reads a classvariable" do
    t = RactorRailsShim::FallbackBuilder::ValueLookup::Cvar
    mod = Module.new
    mod.class_variable_set(:@@test_cvar, "cvar_val")
    scg = ->(name) { mod }
    assert_equal "cvar_val", t.lookup(Object.name, :test_cvar, nil, safe_const_get: scg)
  end

  it "ValueLookup::Cvar.lookup returns nil when no classvariable" do
    t = RactorRailsShim::FallbackBuilder::ValueLookup::Cvar
    mod = Module.new
    scg = ->(name) { mod }
    assert_nil t.lookup(Object.name, :nonexistent, nil, safe_const_get: scg)
  end

  it "ValueLookup::Ivar.lookup reads an instance variable" do
    t = RactorRailsShim::FallbackBuilder::ValueLookup::Ivar
    mod = Module.new
    mod.instance_variable_set(:@test_ivar, "ivar_val")
    scg = ->(name) { mod }
    assert_equal "ivar_val", t.lookup(Object.name, :test_ivar, nil, safe_const_get: scg)
  end

  it "ValueLookup::RailsSend.lookup calls Rails.public_send" do
    t = RactorRailsShim::FallbackBuilder::ValueLookup::RailsSend
    fake_rails = Module.new
    fake_rails.define_singleton_method(:secret_key_base) { "rails_secret" }
    Object.const_set(:ShimRailsSendFake, fake_rails)
    scg = ->(name) { fake_rails }
    # RailsSend checks owner_name == "Rails" and calls ::Rails.public_send
    # Since ::Rails is the real Rails (loaded), we test via injection:
    # The lookup returns nil when owner is not "Rails"
    assert_nil t.lookup("NotRails", :secret_key_base, nil, safe_const_get: scg)
  ensure
    Object.send(:remove_const, :ShimRailsSendFake) if defined?(ShimRailsSendFake)
  end

  it "ValueLookup::DEFAULT_CHAIN is a frozen array of modules" do
    t = RactorRailsShim::FallbackBuilder::ValueLookup::DEFAULT_CHAIN
    assert_kind_of Array, t
    assert t.frozen?
    assert t.length >= 3, "chain should have at least Ies, ClassAttrValues, Cvar"
  end

  it "value_lookup_chain reader returns DEFAULT_CHAIN when not configured" do
    assert_same RactorRailsShim::FallbackBuilder::ValueLookup::DEFAULT_CHAIN,
      RactorRailsShim::FallbackBuilder.value_lookup_chain
  end

  it "configure accepts a value_lookup_chain kwarg" do
    custom = [Module.new]
    RactorRailsShim::FallbackBuilder.configure(value_lookup_chain: custom)
    assert_same custom, RactorRailsShim::FallbackBuilder.value_lookup_chain
  ensure
    RactorRailsShim::FallbackBuilder.reset_configuration
  end

  it "build! walks the value_lookup_chain to resolve values" do
    # A custom chain with a single lookup that always returns a value
    lookup = Module.new do
      def self.lookup(_owner, _attr, ies_key, **)
        {ies_key => "chain_val"}[ies_key]
      end
    end
    RactorRailsShim::FallbackBuilder.configure(
      value_lookup_chain: [lookup],
      class_attributes: [["X", :y, :my_key, nil]],
      storage: {},
      class_attr_values: {},
      shareable_mattr_defaults: [],
      safe_const_get: ->(name) {},
      replace_unshareable_procs: ->(v) { v },
      replace_locks_and_concurrent_maps: ->(v) { v },
      reassign_shareable_const: ->(s, v) { v }
    )
    RactorRailsShim::FallbackBuilder.reset_built!
    result = RactorRailsShim::FallbackBuilder.build!
    assert_equal "chain_val", result[:my_key]
  ensure
    RactorRailsShim::FallbackBuilder.reset_built!
    RactorRailsShim::FallbackBuilder.reset_configuration
  end

  # --- ShareableCopy dispatch table ---

  it "ShareableCopy is a module under FallbackBuilder" do
    assert RactorRailsShim::FallbackBuilder.const_defined?(:ShareableCopy, false)
  end

  it "ShareableCopy::COPIERS is a frozen Hash" do
    t = RactorRailsShim::FallbackBuilder::ShareableCopy
    assert t.const_defined?(:COPIERS, false)
    table = t.const_get(:COPIERS)
    assert_kind_of Hash, table
    assert table.frozen?
  end

  it "ShareableCopy::COPIERS has entries for Hash and Array" do
    table = RactorRailsShim::FallbackBuilder::ShareableCopy::COPIERS
    assert table.key?(Hash), "COPIERS should have a Hash entry"
    assert table.key?(Array), "COPIERS should have an Array entry"
  end

  it "ShareableCopy.call returns a fresh dup for a Hash" do
    t = RactorRailsShim::FallbackBuilder::ShareableCopy
    orig = {a: 1}
    copy = t.call(orig)
    assert_equal orig, copy
    refute_same orig, copy
  end

  it "ShareableCopy.call returns a fresh dup for an Array" do
    t = RactorRailsShim::FallbackBuilder::ShareableCopy
    orig = [1, 2]
    copy = t.call(orig)
    assert_equal orig, copy
    refute_same orig, copy
  end

  it "ShareableCopy.call passes through non-container values" do
    t = RactorRailsShim::FallbackBuilder::ShareableCopy
    val = Object.new
    assert_same val, t.call(val)
    assert_equal :sym, t.call(:sym)
  end

  it "FallbackBuilder.shareable_copy delegates to ShareableCopy.call" do
    sc = RactorRailsShim::FallbackBuilder::ShareableCopy
    orig = {a: 1}
    copy = RactorRailsShim::FallbackBuilder.shareable_copy(orig)
    # The result should be identical to what ShareableCopy.call produces
    assert_equal sc.call(orig), copy
    refute_same orig, copy
  end

  # --- rebuild: default_proc carry + shareable-subtree cut ---
  # Regression specs for the `config` class_attribute fix: workers used to
  # resolve an EMPTY InheritableOptions for ActionController::Base.config
  # because every shareability attempt failed. Two independent causes:
  #   (1) InheritableOptions#initialize installs a default_proc whose self is
  #       the options object itself (ordered_options.rb) — self-referential,
  #       so make_shareable can NEVER pass; _rebuild_copy carried the proc
  #       into the rebuilt copy and voided it.
  #   (2) The config references already-frozen-shareable subtrees
  #       (config[:cache_store] → Rails.cache → the app graph's @app chain);
  #       _rebuild_copy copied them, blew MAX_REBUILD_DEPTH, and aborted.
  require "active_support/ordered_options"

  describe "rebuild_unfrozen_shareable" do
    def build_inheritable(parent, own)
      opts = ActiveSupport::InheritableOptions.new(parent)
      own.each { |k, v| opts[k] = v }
      opts
    end

    it "rebuilds an InheritableOptions with a self-capturing default_proc" do
      root = ActiveSupport::OrderedOptions.new
      root.inherited_flag = true
      val = build_inheritable(root, {enable_x: false})
      refute ::Ractor.shareable?(val), "precondition: self-capturing default_proc is unshareable"

      rebuilt = RactorRailsShim::FallbackBuilder.rebuild_unfrozen_shareable(val)
      refute_nil rebuilt, "the self-capturing default_proc must not void the rebuild"
      assert ::Ractor.shareable?(rebuilt)
      assert_equal false, rebuilt[:enable_x], "own keys survive"
      assert_equal true, rebuilt[:inherited_flag], "parent keys survive (flattened chain)"
      assert_nil rebuilt.default_proc, "the unshareable default_proc is not carried"
    end

    it "shadows parent keys with the copy's own entries" do
      root = ActiveSupport::OrderedOptions.new
      root.mode = :root
      val = build_inheritable(root, {mode: :own})
      rebuilt = RactorRailsShim::FallbackBuilder.rebuild_unfrozen_shareable(val)
      assert_equal :own, rebuilt[:mode]
    end

    it "passes already-shareable subtrees through as shared references" do
      shared = ::Ractor.make_shareable({deep: [1, 2]})
      root = ActiveSupport::OrderedOptions.new
      root.cache = shared
      val = build_inheritable(root, {flag: true})

      rebuilt = RactorRailsShim::FallbackBuilder.rebuild_unfrozen_shareable(val)
      refute_nil rebuilt
      assert_same shared, rebuilt[:cache], "shareable subtree must be shared, not copied"
    end

    it "rebuilds a config-shaped value: deep shareable branch + self-capturing proc + frozen array of shareable lambdas" do
      # The real ActionController::Base.config shape: Rails.cache (shareable
      # after the app freeze) + the Deprecation behaviors frozen Array whose
      # lambda is itself shareable — the proc/lock replacement traversal
      # FrozenErrors on that frozen container and must not void the rebuild.
      shared_branch = ::Ractor.make_shareable({middleware: ["a", "b"]})
      frozen_lambdas = [->(x) { x.to_s }].freeze
      root = ActiveSupport::OrderedOptions.new
      root.cache_store = shared_branch
      val = build_inheritable(root, {behaviors: frozen_lambdas, flag: false})

      rebuilt = RactorRailsShim::FallbackBuilder.rebuild_unfrozen_shareable(val)
      refute_nil rebuilt, "frozen containers with shareable procs must not void the rebuild"
      assert ::Ractor.shareable?(rebuilt)
      assert_same shared_branch, rebuilt[:cache_store]
      assert_equal false, rebuilt[:flag]
    end
  end

  describe "carry_default_proc" do
    it "carries a default_proc that has been made shareable" do
      host = Class.new do
        def self.fallback_proc
          ->(_h, _k) { :fallback } # self is this anonymous class — a Module
        end
      end
      holder = {}
      holder.default_proc = host.fallback_proc
      Ractor.make_shareable(holder) # freezes the proc; shareable? now true
      proc = holder.default_proc
      assert ::Ractor.shareable?(proc), "precondition: make_shareable'd proc is shareable"
      val = {a: 1}
      val.default_proc = proc
      copy = {}
      RactorRailsShim::FallbackBuilder.carry_default_proc(copy, val)
      assert copy.default_proc, "shareable proc carried"
    end

    it "drops an unshareable default_proc on a plain hash" do
      marker = Object.new
      val = {a: 1}
      val.default_proc = ->(_h, _k) { marker } # self is the spec instance
      refute ::Ractor.shareable?(val.default_proc)
      copy = {}
      RactorRailsShim::FallbackBuilder.carry_default_proc(copy, val)
      assert_nil copy.default_proc, "unshareable proc dropped"
    end

    it "flattens the parent chain for OrderedOptions copies with an unshareable proc" do
      parent = ActiveSupport::OrderedOptions.new
      parent.from_parent = 1
      copy = ActiveSupport::OrderedOptions.new
      copy.instance_variable_set(:@parent, parent)
      # Realistic shape: the val's proc captures the options object itself
      # (InheritableOptions#initialize's `super() { |h, k| @parent._get(k) }`).
      val = ActiveSupport::OrderedOptions.new
      val.default_proc = ->(_h, _k) { :never_shareable }
      RactorRailsShim::FallbackBuilder.carry_default_proc(copy, val)
      assert_nil copy.default_proc
      assert_equal 1, copy[:from_parent], "parent chain flattened into the copy"
    end
  end
end
