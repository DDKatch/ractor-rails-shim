# frozen_string_literal: true

# FallbackBuilder: the shareable-fallback builder role extracted from the
# RactorRailsShim god module (Issue #13, Step 13.3; POODR §1 SRP).
#
# Owns the framework-config shareable fallback that worker Ractors read when
# their own IES slot is empty:
#   - build!                scan CLASS_ATTRIBUTES → shareable fallback Hash
#   - try_make_shareable     best-effort shareable replacement for one value
#   - shareable_copy         fresh dup of a mutable default container
#
# `CLASS_ATTRIBUTES`, `SHAREABLE_MATTR_DEFAULTS`, `SHAREABLE_FALLBACK`, and
# `CLASS_ATTR_VALUES` stay constants on `RactorRailsShim` (shared registries
# written by the class_attribute/mattr patches); this object reads and
# reassigns them via the configure seam, defaulting to the facade lookups
# (`class_attributes`, `class_attr_values`, `shareable_mattr_defaults`,
# `storage`, `safe_const_get`, `replace_unshareable_procs`,
# `replace_locks_and_concurrent_maps`, `reassign_shareable_const`). The
# traversal helpers (`_replace_unshareable_procs!`,
# `_replace_locks_and_concurrent_maps!`) live on ShareabilityTraversal
# (Issue #13, Step 13.2). This matches the Freezers::* and
# ConstantShareabilizer pattern (Issue #23, POODR §2 Dependencies).
#
# The `@built` idempotency flag lives on `FallbackBuilder` itself
# (Issue #24, POODR §2 — own your own state).
#
# The RactorRailsShim singleton keeps facade methods that delegate, so
# reassign_const_spec and the integration spec keep passing unchanged.

module RactorRailsShim
  module FallbackBuilder
    extend RoleDefaults

    @built = false
    @safe_const_get = nil
    @replace_unshareable_procs = nil
    @replace_locks_and_concurrent_maps = nil
    @reassign_shareable_const = nil
    @class_attributes = nil
    @class_attr_values = nil
    @shareable_mattr_defaults = nil
    @storage = nil
    @value_lookup_chain = nil

    # Inject the callable + registry collaborators. The callables:
    # `safe_const_get(path)` → value|nil; `replace_unshareable_procs(val)`
    # and `replace_locks_and_concurrent_maps(val)` mutate val in place;
    # `reassign_shareable_const(sym, value)` reassigns the shareable
    # constant. The registries: `class_attributes` (CLASS_ATTRIBUTES
    # array), `class_attr_values` (CLASS_ATTR_VALUES store),
    # `shareable_mattr_defaults` (SHAREABLE_MATTR_DEFAULTS array),
    # `storage` (IES storage, hash-like: storage[ies_key]). The lookup
    # chain: `value_lookup_chain` (Array of lookup modules, each
    # responding to `.lookup(owner, attr_name, ies_key, **ctx) -> val|nil`).
    # Passing `nil` for any (or calling `reset_configuration`) restores
    # the facade-lookup default for that collaborator.
    def self.configure(safe_const_get: nil, replace_unshareable_procs: nil,
      replace_locks_and_concurrent_maps: nil,
      reassign_shareable_const: nil, class_attributes: nil,
      class_attr_values: nil, shareable_mattr_defaults: nil,
      storage: nil, value_lookup_chain: nil)
      @safe_const_get = safe_const_get
      @replace_unshareable_procs = replace_unshareable_procs
      @replace_locks_and_concurrent_maps = replace_locks_and_concurrent_maps
      @reassign_shareable_const = reassign_shareable_const
      @class_attributes = class_attributes
      @class_attr_values = class_attr_values
      @shareable_mattr_defaults = shareable_mattr_defaults
      @storage = storage
      @value_lookup_chain = value_lookup_chain
    end

    # Restore the default (facade-lookup) collaborators. Test seam.
    def self.reset_configuration
      @safe_const_get = nil
      @replace_unshareable_procs = nil
      @replace_locks_and_concurrent_maps = nil
      @reassign_shareable_const = nil
      @class_attributes = nil
      @class_attr_values = nil
      @shareable_mattr_defaults = nil
      @storage = nil
      @value_lookup_chain = nil
    end

    def self.safe_const_get
      @safe_const_get || default_safe_const_get
    end

    def self.replace_unshareable_procs
      @replace_unshareable_procs || RactorRailsShim::ShareabilityTraversal.method(:replace_unshareable_procs!)
    end

    def self.replace_locks_and_concurrent_maps
      @replace_locks_and_concurrent_maps || RactorRailsShim::ShareabilityTraversal.method(:replace_locks_and_concurrent_maps!)
    end

    def self.reassign_shareable_const
      @reassign_shareable_const || RactorRailsShim.method(:_reassign_shareable_const)
    end

    def self.class_attributes
      @class_attributes || RactorRailsShim::Registry.class_attributes
    end

    def self.class_attr_values
      @class_attr_values || RactorRailsShim::Registry.class_attr_values
    end

    def self.shareable_mattr_defaults
      @shareable_mattr_defaults || RactorRailsShim::Registry.shareable_mattr_defaults
    end

    def self.storage
      @storage || RactorRailsShim.storage
    end

    def self.value_lookup_chain
      @value_lookup_chain || ValueLookup::DEFAULT_CHAIN
    end

    # ValueLookup: Chain of Responsibility for resolving class_attribute /
    # mattr_accessor values during fallback build (Issue #40, POODR §5b).
    # Each link is a module responding to
    # `.lookup(owner_name, attr_name, ies_key, **ctx) -> val|nil`. The
    # chain is walked in order; the first non-nil value wins. The five
    # sequential `if val.nil? && ...` branches in `build!` become a loop
    # over the chain — adding a new lookup source is a one-line module
    # instead of a new `elsif`.
    module ValueLookup
      # IES slot — the primary source for class_attribute values.
      module Ies
        def self.lookup(_owner_name, _attr_name, ies_key, storage:, **)
          storage[ies_key]
        end
      end

      # CLASS_ATTR_VALUES — the main-Ractor store for values whose IES slot
      # was never written but whose definition-time DEFAULT was mutated
      # during boot (e.g. AbstractController::Base's `config`).
      module ClassAttrValues
        def self.lookup(_owner_name, _attr_name, ies_key, class_attr_values:, main: ::Ractor.main?, **)
          return nil unless main
          class_attr_values[ies_key]
        end
      end

      # @@class_variable — for mattr_accessor: the value may have been
      # written to @@sym after define-time (e.g. by an initializer).
      module Cvar
        def self.lookup(owner_name, attr_name, _ies_key, safe_const_get:, **)
          return nil unless owner_name && attr_name.is_a?(Symbol)
          owner_mod = safe_const_get.call(owner_name)
          return nil unless owner_mod && owner_mod.class_variable_defined?("@@#{attr_name}")
          owner_mod.class_variable_get("@@#{attr_name}")
        rescue StandardError
          nil
        end
      end

      # @instance_variable — for raw class ivars (PathRegistry, etc.):
      # read @<attr_name> in main.
      module Ivar
        def self.lookup(owner_name, attr_name, _ies_key, safe_const_get:, **)
          return nil unless owner_name && attr_name.is_a?(Symbol)
          owner_mod = safe_const_get.call(owner_name)
          return nil unless owner_mod && owner_mod.instance_variable_defined?("@#{attr_name}")
          owner_mod.instance_variable_get("@#{attr_name}")
        rescue StandardError
          nil
        end
      end

      # Rails module accessors — for owner_name == "Rails": the value may
      # live in the @ivar set by Rails' own writer or lazy-init'd by
      # Rails' own reader. Read via the actual accessor in main.
      module RailsSend
        def self.lookup(owner_name, attr_name, _ies_key, **)
          return nil unless owner_name == "Rails" && defined?(::Rails)
          ::Rails.public_send(attr_name) if ::Rails.respond_to?(attr_name, false)
        rescue StandardError
          nil
        end
      end

      # The default lookup chain, walked in order by build!. Frozen at
      # load time; the `configure` seam injects a custom chain for tests.
      DEFAULT_CHAIN = [
        Ies,
        ClassAttrValues,
        Cvar,
        Ivar,
        RailsSend
      ].freeze
    end

    # Has build! run? Lives on FallbackBuilder (Issue #24 — own your
    # own state), NOT on the facade singleton.
    def self.built?
      @built
    end

    # Clear the built flag. Test seam + reinstall seam.
    def self.reset_built!
      @built = false
    end

    # Build the shareable fallback for every class_attribute / mattr_accessor
    # value the shim has rerouted. For each registered attribute we:
    #   1. Read the main-ractor value (from its IES slot, which `redefine`
    #      seeded at class_attribute-definition time).
    #   2. Make it shareable (deep-freeze + callable-replacement for any Procs
    #      it holds — same technique as make_app_shareable!, applied to the
    #      config sub-graph).
    #   3. Store under the IES key in a frozen Hash on RactorRailsShim, which
    #      is readable from every Ractor (it's a constant).
    # Workers' class_attribute readers fall back to this when their own IES
    # slot is nil. Must run in the main Ractor. Idempotent (guarded by
    # @built on FallbackBuilder itself).
    def self.build!
      return nil if @built
      @built = true

      fallback = {}
      chain = value_lookup_chain
      lookup_ctx = {
        storage: storage,
        class_attr_values: class_attr_values,
        main: ::Ractor.main?,
        safe_const_get: safe_const_get
      }
      class_attributes.each do |(owner_name, attr_name, ies_key, default_val)|
        # Skip the Rails logger — it's intrinsically unshareable (IO + Mutex +
        # mutable formatter) and workers build their own per-Ractor logger
        # via the patched reader. Trying to make it shareable would freeze the
        # IO, breaking logging in main too.
        next if owner_name == "Rails" && attr_name == :logger

        # Walk the ValueLookup chain to resolve the value. The first
        # non-nil result wins; if all links return nil, val stays nil.
        val = nil
        chain.each do |link|
          val = link.lookup(owner_name, attr_name, ies_key, **lookup_ctx)
          break unless val.nil?
        end

        shareable_val = nil
        # Try the live value first.
        if !val.nil?
          shareable_val = try_make_shareable(val, owner_name, attr_name)
        end
        # If the live value couldn't be shared (e.g. __callbacks holds
        # self-capturing Procs), fall back to the definition-time default.
        # For a frozen shared app this is correct: boot-time callbacks
        # already ran in main; workers treat them as already-run
        # (empty/no-op). The default is dup'd if it's a mutable container
        # (Hash/Array) so each entry in the fallback is an independent
        # shareable copy.
        if shareable_val.nil? && !default_val.nil?
          shareable_val = try_make_shareable(shareable_copy(default_val), owner_name, attr_name, default: true)
        end

        fallback[ies_key] = shareable_val if shareable_val
      end

      # The class_attributes loop above only seeds the declaring-module's
      # value (keyed by its per-owner key). Per-subclass overrides written
      # through the class_attribute writer land in CLASS_ATTR_VALUES under
      # their OWN per-owner keys (e.g. Api::PostsController's
      # `mimes_for_respond_to = {json: {}}`). Workers resolve values via an
      # ancestor walk keyed by each class's per-owner key, so the frozen
      # SHAREABLE_FALLBACK must contain those per-subclass entries too.
      class_attr_values.each do |kkey, val|
        next if kkey.to_s.include?("logger")
        attr_name = kkey.to_s.sub(/\Aractor_rails_shim_class_attr_\d+_/, "").to_sym
        shareable_val = try_make_shareable(val, nil, attr_name)
        fallback[kkey] = shareable_val if shareable_val
      end

      fallback.freeze
      Ractor.make_shareable(fallback)

      # Make the shareable mattr-defaults subset shareable too (workers
      # read it via the constant). Frozen + reassigned via the centralized
      # helper.
      shareable_mattr_defaults.freeze
      Ractor.make_shareable(shareable_mattr_defaults)

      reassign_shareable_const.call(:SHAREABLE_FALLBACK, fallback)
      reassign_shareable_const.call(:SHAREABLE_MATTR_DEFAULTS, shareable_mattr_defaults)

      # Snapshot the per-worker re-arm blocks (on_worker_boot) into a frozen
      # readable constant. Registered after this point are still runnable in
      # main's registry but won't reach already-spawned workers.
      boot_blocks = worker_boot_blocks_for_snapshot
      reassign_shareable_const.call(:WORKER_BOOT_BLOCKS, boot_blocks) if boot_blocks

      fallback
    end

    def self.worker_boot_blocks_for_snapshot
      blocks = Registry.worker_boot_blocks
      return nil if blocks.empty?
      Ractor.make_shareable(blocks.dup.freeze) rescue nil
    end

    # Best-effort attempt to make `val` shareable (callable-replacement for
    # Procs + lock-replacement + make_shareable). Returns the shareable val,
    # or nil if it can't be made shareable. On failure, emits a warning
    # (unless `default:` — defaults are expected to sometimes be unshareable,
    # so we skip the noise).
    def self.try_make_shareable(val, owner_name, attr_name, default: false)
      # __callbacks and validators hold callback chains / validator
      # instances with self-capturing Procs that can NEVER be made
      # shareable. This is expected: workers correctly treat callbacks as
      # already-run (the nil-safe run_callbacks patch yields the block
      # directly). Skip the attempt entirely — don't waste cycles traversing
      # the graph, and don't emit warnings for known-expected failures.
      attr_sym = attr_name.to_s
      return nil if attr_sym.end_with?("__callbacks", "__validators", "default_connection_handler") ||
        attr_sym.include?("default_connection_handler")
      # NOTE: `queue_adapter` is deliberately NOT in this skip list. Adapter
      # instances differ wildly in shareability — AsyncAdapter holds an
      # unshareable @scheduler (threads/Mutex) and correctly falls back to
      # the declared default below — but stateless DB-write adapters (the
      # production-relevant case: SolidQueueAdapter, whose `enqueue` is just
      # `SolidQueue::Job.enqueue(active_job)`) freeze fine, and workers NEED
      # the real adapter (row 110: perform_later from a worker must write a
      # solid_queue_jobs row, not inline-execute on the async scheduler).
      # Let try_make_shareable decide per value.

      # Try a plain deep-freeze FIRST. Several class attributes (notably
      # ActiveRecord's `_reflections`, a Hash of Reflection objects) ARE
      # genuinely shareable as-is — their Procs are self-contained — but the
      # proc/lock-replacement traversal that runs first in the old order
      # mutates the value in a way that then defeats Ractor.make_shareable,
      # so the attribute fell back to nil in workers and broke associations
      # (`_reflect_on_association` -> `nil[]`). A plain make_shareable
      # succeeds for these. Only fall back to the (slower) replacement
      # traversal when the plain attempt raises — that path is still required
      # for values whose Procs capture unshareable state (it swaps them for
      # shareable callables). Either order produces a correct shareable
      # value; plain-first just avoids the spurious failure.
      begin
        Ractor.make_shareable(val)
        val
      rescue StandardError
        begin
          replace_unshareable_procs.call(val)
          replace_locks_and_concurrent_maps.call(val)
          Ractor.make_shareable(val)
          val
        rescue StandardError => e2
          # Final fallback: REBUILD the value. A failed plain make_shareable
          # deep-freezes the graph up to the first unshareable Proc, so the
          # replacement traversal above can no longer mutate the frozen
          # parents (FrozenError is swallowed by the funnel) and the Procs
          # survive into attempt 2, which fails again. Observed with
          # ActionText: `has_rich_text :content` adds a has_one reflection
          # whose @scope is `proc { instance_exec(-> { where(name: name) }) }`
          # (builder/association.rb) — the wrapper Proc's binding captures the
          # inner lambda, whose self is the model class. Plain attempt 1
          # freezes the Reflection objects, attempt 2 can't swap the Proc.
          # Rebuild: identity-memoized deep copy that drops the failed-freeze
          # poison (dup drops the frozen flag), traversal replaces Procs on
          # the MUTABLE copies, then make_shareable the rebuilt value. Only
          # reached when plain + traversal both fail, so previously-green
          # attributes keep their (semantics-preserving) plain path.
          rebuilt = rebuild_unfrozen_shareable(val)
          return rebuilt if rebuilt
          unless default
            warn "ractor-rails-shim: could not make attribute " \
                 "#{owner_name}##{attr_name} shareable (#{e2.class}: #{e2.message[0, 80]}); workers will fall back to default or nil"
          end
          nil
        end
      end
    end

    # Rebuild a value that plain make_shareable + the in-place traversal both
    # failed on (see try_make_shareable for the failure anatomy). Produces an
    # identity-memoized deep copy: every mutable object is dup'd (dup drops
    # the frozen flag, un-poisoning the failed plain attempt), child references
    # are rewritten through the memo so the INTERNAL GRAPH stays intact
    # (reflection chains like ThroughReflection#delegate_reflection keep
    # pointing at one shared object — only now at the shared COPY), Procs are
    # carried over as-is so the replacement traversal can swap them on the
    # now-mutable parents, then the traversal + lock-replacement + plain
    # make_shareable run on the rebuilt value.
    #
    # Modules, Symbols, Strings, and Numerics are shared as-is (immutable or
    # legitimately shared globals). Any object that can't be dup'd aborts the
    # rebuild (nil) — the caller then keeps the old warn-and-nil behavior.
    def self.rebuild_unfrozen_shareable(val)
      memo = {}
      fresh = _rebuild_copy(val, memo, 0)
      # Best-effort replacements: a failure here must NOT void the rebuild.
      # The fresh copy can legitimately contain frozen containers holding
      # ALREADY-SHAREABLE procs (e.g. the Deprecation behaviors lambda) —
      # replace_unshareable_procs! flags them, then FrozenErrors trying to
      # swap the proc inside the frozen Array. The final make_shareable is
      # the authority: if it passes, the rebuilt value is correct as-is.
      begin
        replace_unshareable_procs.call(fresh)
      rescue StandardError
        nil
      end
      begin
        replace_locks_and_concurrent_maps.call(fresh)
      rescue StandardError
        nil
      end
      Ractor.make_shareable(fresh)
      fresh
    rescue StandardError
      nil
    end

    MAX_REBUILD_DEPTH = 12

    # Aborts a _rebuild_copy run. Raised — NOT returned — because `nil` is a
    # perfectly legitimate VALUE in the graphs we copy (a belongs_to
    # reflection's @class_name/@klass/@scope are nil until first use), so a
    # nil sentinel would abort on well-formed data and get silently stored
    # into Hash copies (observed: `_reflections` rebuilt as
    # { user: nil, ... } because every reflection has nil ivars).
    class RebuildAbort < StandardError; end

    # Identity-memoized unfreezing copy. Returns a fresh copy of `val` with
    # the same structure; cycles and DAGs collapse onto one copy each.
    # Raises RebuildAbort when the value can't be copied.
    #
    # Hash/Array SUBCLASSES (e.g. ActiveSupport::InheritableOptions — the
    # `config` object ActionController delegates `default_static_extension`
    # to) are re-instantiated as their own class, NOT collapsed to plain
    # Hash/Array: their behavior lives in defined methods / method_missing,
    # which a plain copy would silently drop (workers would then read
    # config fine in the main process but crash on every delegation in the
    # worker). If the subclass can't be re-instantiated, abort — the caller
    # keeps the previous warn-and-nil behavior, and worker reads fall back
    # to their (proven) recompute path.
    def self._rebuild_copy(val, memo, depth)
      raise RebuildAbort if depth > MAX_REBUILD_DEPTH
      return val if val.is_a?(Module) || val.is_a?(Symbol) ||
        val.is_a?(String) || val.is_a?(Numeric) || val.equal?(true) || val.equal?(false) || val.equal?(nil)
      # Already-shareable subtrees pass through as SHARED references. build!
      # runs as the last step of make_app_shareable! (step 15, after the app
      # freeze), so values like `config[:cache_store]` (→ Rails.cache → the
      # app graph's middleware @app chain) are frozen shareable by now.
      # Copying them would walk the whole app graph through its @app cycles
      # and blow MAX_REBUILD_DEPTH (RebuildAbort → the value falls back to
      # nil and workers keep the empty default). Passing the subtree through
      # keeps the reference AND ends the recursion.
      return val if ::Ractor.shareable?(val)
      return memo[val.object_id] if memo.key?(val.object_id)
      return val if val.is_a?(Proc) # carried as-is; traversal replaces later

      copy =
        case val
        when Hash
          begin
            val.class.new
          rescue StandardError
            raise RebuildAbort
          end
        when Array
          begin
            val.class.new
          rescue StandardError
            raise RebuildAbort
          end
        else
          raise RebuildAbort unless val.respond_to?(:dup)
          val.dup
        end
      memo[val.object_id] = copy
      val.instance_variables.each do |ivar|
        copy.instance_variable_set(ivar, _rebuild_copy(val.instance_variable_get(ivar), memo, depth + 1))
      end
      carry_default_proc(copy, val)
      if copy.is_a?(Hash)
        val.each { |k, v| copy[_rebuild_copy(k, memo, depth + 1)] = _rebuild_copy(v, memo, depth + 1) }
      elsif copy.is_a?(Array)
        val.each { |v| copy << _rebuild_copy(v, memo, depth + 1) }
      end
      copy
    end

    # Carry `val`'s Hash default_proc into the rebuilt copy — or, when that
    # can never be shareable, flatten the parent chain into the copy instead.
    #
    # Why not carry unconditionally? InheritableOptions#initialize installs a
    # default_proc whose `self` is the options object itself
    # (`super() { |h, k| @parent._get(k) }` — ordered_options.rb). A proc's
    # self must be shareable for Ractor.make_shareable to pass, and the
    # options object is what we are freezing — self-referential, so the
    # attempt can NEVER succeed. Carrying that proc into the rebuilt copy
    # defeats the final make_shareable and the whole rebuild returns nil:
    # observed with ActionController::Base's `config` class_attribute (all
    # three try_make_shareable attempts failed → workers fell back to the
    # empty definition-time default → every worker config read resolved nil,
    # e.g. the ActionController::LogSubscriber fragment-log guard read
    # enable_fragment_cache_logging → nil and silently skipped).
    #
    # Rule: carry the default_proc only when it is already shareable.
    # Otherwise, for OrderedOptions-family copies, flatten the @parent
    # chain (root-first, so nearer ancestors shadow further ones and the
    # copy's own entries — populated right after, in _rebuild_copy — win
    # over everything): worker lookups keep resolving parent keys as a
    # frozen snapshot, and missing keys resolve to nil instead of the
    # proc's parent walk. Non-OrderedOptions hashes just drop the proc
    # (missing-key reads return nil; same degradation spirit as the
    # no-op-Procs replacement).
    def self.carry_default_proc(copy, val)
      proc = val.default_proc
      return unless copy.is_a?(Hash) && proc
      if ::Ractor.shareable?(proc)
        copy.default_proc = proc
      elsif defined?(ActiveSupport::OrderedOptions) && copy.is_a?(ActiveSupport::OrderedOptions)
        flatten_options_parent_chain(copy)
      end
    rescue StandardError
      nil
    end

    # Merge the @parent chain of a rebuilt OrderedOptions/InheritableOptions
    # copy into the copy itself, root-first (so nearer ancestors shadow
    # further ones; the copy's own entries are written after this and win).
    # The @parent ivar must already be the REBUILT parent copy (carry_default_proc
    # runs after the ivars loop). The chain terminates on the root's plain
    # Hash `@parent = {}` sentinel or any non-Hash.
    def self.flatten_options_parent_chain(copy)
      chain = []
      parent = copy.instance_variable_defined?(:@parent) ? copy.instance_variable_get(:@parent) : nil
      while parent.is_a?(Hash)
        chain << parent
        parent = parent.instance_variable_defined?(:@parent) ? parent.instance_variable_get(:@parent) : nil
      end
      chain.reverse_each do |ancestor|
        ancestor.each do |k, v|
          # Skip logger entries — the same rule the class_attr loop below
          # applies (`kkey.to_s.include?("logger")`). The app config's
          # :logger value is the tagged main-process logger (intrinsically
          # unshareable, IO + Mutex + a TaggedLogging formatter whose
          # @thread_key is lazily set worker-side — logging on the frozen
          # copy raises FrozenError). Workers route logger reads through the
          # patched readers to the live per-worker Rails.logger; carrying
          # the frozen logger into the worker-visible config is dead weight
          # at best and a crash path for raw OrderedOptions reads.
          copy[k] = v unless k.to_s.include?("logger")
        end
      end
    end

    # Return a fresh copy of a mutable default container (Hash/Array) so the
    # fallback entry is independent. Frozen/shareable defaults pass through.
    # Uses the ShareableCopy dispatch table (Issue #40, POODR §5b).
    def self.shareable_copy(val)
      ShareableCopy.call(val)
    end

    # Dispatch table for shareable copies of mutable default containers.
    # Replaces the case/if type-switch in FallbackBuilder.shareable_copy and
    # GlobalConstantFreezer.call. Adding a new shareable-copy type is a
    # one-line table entry (Issue #40, POODR §5b).
    module ShareableCopy
      COPIERS = {
        Hash => ->(v) { v.dup },
        Array => ->(v) { v.dup }
      }.freeze

      def self.call(val)
        copier = COPIERS.find { |klass, _| val.is_a?(klass) }&.last
        copier ? copier.call(val) : val
      end
    end
  end
end
