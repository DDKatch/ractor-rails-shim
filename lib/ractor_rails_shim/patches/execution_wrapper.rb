# frozen_string_literal: true

# Patch ActiveSupport::ExecutionWrapper.active_key to not write a class
# ivar from a worker Ractor. The original is `@active_key ||= :"..."`,
# a raw class-ivar write — illegal from non-main Ractors. The value is a
# frozen Symbol (pure function of object_id), so we route the cache
# through IES (per-Ractor; each Ractor computes the same Symbol from the
# same object_id, so the cached value is identical across Ractors).
# ExecutionWrapper is the base for Reloader/Executor; `active_key` is
# called on every request via ActionDispatch::Executor middleware.
#
# Also patches ActiveSupport::Callbacks#run_callbacks to tolerate nil
# __callbacks, and ActiveSupport::Notifications.notifier to not read @notifier.

module RactorRailsShim
  class << self
    def install_execution_wrapper
      return if @exec_wrapper_patched
      @exec_wrapper_patched = true
      _register_patch :execution_wrapper, "8.1"
      if defined?(::ActiveSupport::ExecutionWrapper)
        patch_execution_wrapper!
      else
        @ew_tp = TracePoint.new(:class) do |trace|
          if defined?(::ActiveSupport::ExecutionWrapper) && !@exec_wrapper_registry_patched
            @ew_tp.disable
            patch_execution_wrapper!
          end
        end
        @ew_tp.enable
      end
    end

    def patch_execution_wrapper!
      return if @exec_wrapper_registry_patched
      @exec_wrapper_registry_patched = true
      ew = ::ActiveSupport::ExecutionWrapper
      key = :ractor_rails_shim_exec_wrapper_active_key
      key_str = key.inspect
      # active_key returns :"active_execution_wrapper_<object_id>"; a frozen
      # Symbol is shareable. Compute it once per Ractor and cache in IES.
      ew.singleton_class.module_eval <<-RUBY, __FILE__, __LINE__ + 1
        def active_key
          v = RactorRailsShim.storage[#{key_str}]
          return v unless v.nil?
          return nil if RactorRailsShim.storage.key?(#{key_str})
          sym = :"active_execution_wrapper_\#{object_id}"
          RactorRailsShim.storage[#{key_str}] = sym
          sym
        end
      RUBY

      # Patch ActiveSupport::Callbacks#run_callbacks to tolerate a nil
      # __callbacks (the case in worker Ractors whose class_attribute fallback
      # couldn't be made shareable because callback chains hold frozen,
      # self-capturing Procs). For a frozen, read-only shared app the boot-time
      # callbacks (ExecutionContext push/pop, CurrentAttributes clear) already
      # ran in the main Ractor at boot; worker Ractors don't need to re-run
      # them per request (CurrentAttributes/ExecutionContext are thread-local,
      # hence per-Ractor, and start empty in a fresh worker). When __callbacks
      # is nil, run_callbacks just yields the block — matching the empty-chain
      # fast path in the original. (Method body lives in active_support.rb.)
      _install_callbacks_nil_safe_patch

      # Patch ActiveSupport::Notifications.notifier to not read the @notifier
      # class ivar from a worker Ractor. The original is `attr_accessor
      # :notifier` with `@notifier = Fanout.new` set at module load — a raw
      # class ivar holding a Fanout (which has a Mutex + subscriber Procs,
      # both unshareable). Workers get their own per-Ractor Fanout (no
      # subscribers — instrumentation is a no-op in workers, which is correct
      # for a read-only shared app where log subscribers already ran in main).
      # `notifier` is read by `instrumenter` (per-request via Rails::Rack::Logger).
      # (Method body lives in active_support.rb.)
      _install_notifications_notifier_patch

      # Re-run ActiveRecord's per-request QUERY CACHE hook in workers. The
      # nil-safe run_callbacks patch above skips every Executor callback
      # chain worker-side (nil __callbacks); that chain also carries the
      # QueryCache::ExecutorHooks run/complete pair, so worker requests
      # re-executed every repeated identical SELECT (live kino measurement:
      # "(27 queries, 0 cached)" where stock main reports
      # "(27 queries, 6 cached)" for the same cold request). This restores
      # just that hook — main keeps the real chain, so there is no
      # double-run. (Method body lives in active_support.rb.)
      _install_ar_query_cache_patch
    end
  end
end
