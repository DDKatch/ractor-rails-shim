# frozen_string_literal: true

# Regression spec for the worker-side AR query-cache hook replay
# (patches/active_support.rb `_install_ar_query_cache_patch`).
#
# The shim skips every ActiveSupport::Executor callback chain in worker
# Ractors (the __callbacks class_attribute falls back to nil — see
# `_install_callbacks_nil_safe_patch`). ActiveRecord's per-request query
# cache lives on that SAME chain (QueryCache::ExecutorHooks, registered via
# ExecutionWrapper.register_hook): ExecutorHooks.run enables the pool query
# caches at request start and ExecutorHooks.complete(pools) disables + clears
# them at request end. With the chain skipped, worker requests re-execute
# every repeated identical SELECT inside a request — measured live (kino
# :ractor, /posts cold, 2026-11-14): the worker Completed line reported
# "(27 queries, 0 cached)" where stock main reported "(27 queries, 6 cached)"
# for the same truncated-store request.
#
# The patch wraps ActiveSupport::Executor#run!/complete! to run that hook
# directly in workers (main keeps the real chain). These specs verify:
#   - the alias wiring exists,
#   - main does NOT run the hook (no double-run with the real chain),
#   - the worker branch runs it at request start, parks the returned pool
#     list in IsolatedExecutionState, and feeds it to complete at request end,
#   - complete is skipped when run never parked pools,
#   - hook failures are swallowed (a query-cache plumbing error must never
#     500 a request).
#
# ActiveRecord is not part of the shim bundle, so ::ActiveRecord::QueryCache::
# ExecutorHooks is faked with recorder singleton methods (the patch resolves
# the constants at CALL time, so the fake is picked up transparently).
#
# Run: bundle exec ruby -Ilib -Ispec spec/ar_query_cache_patch_spec.rb

require "minitest/autorun"
require_relative "../lib/ractor_rails_shim/patches"
require "active_support/executor"
require "active_support/isolated_execution_state"

class ArQueryCachePatchSpec < Minitest::Spec
  IES_KEY = :ractor_rails_shim_ar_query_cache_pools

  def setup
    @recorder = {run_calls: 0, run_pools: [:pool_a], complete_args: []}
    build_fake_ar
    # The installer sets its done-flag BEFORE the defined? guards (repo
    # convention), so a flag left by another spec's install path would make
    # this install a no-op and the aliases would never exist. Reset it —
    # but only when the aliases are genuinely absent, so re-running setup
    # never stacks the wrapper (each wrap level would call the hook again).
    already_wrapped = ActiveSupport::Executor.instance_method(:run_without_ar_query_cache!) rescue nil
    unless already_wrapped
      RactorRailsShim.instance_variable_set(:@ar_query_cache_patched, nil)
      RactorRailsShim._install_ar_query_cache_patch
    end
  end

  def teardown
    ActiveSupport::IsolatedExecutionState.delete(IES_KEY)
    remove_const_tree
    restore_real_ractor_main
  end

  def test_wraps_executor_run_and_complete
    refute_nil ActiveSupport::Executor.instance_method(:run_without_ar_query_cache!)
    refute_nil ActiveSupport::Executor.instance_method(:complete_without_ar_query_cache!)
  end

  def test_main_ractor_does_not_run_hooks
    executor = ActiveSupport::Executor.new
    executor.run!
    executor.complete!

    assert_equal 0, @recorder[:run_calls]
    assert_empty @recorder[:complete_args]
  ensure
    ActiveSupport::IsolatedExecutionState.delete(ActiveSupport::Executor.active_key) rescue nil
  end

  def test_worker_branch_runs_hook_at_request_start_and_parks_pools
    with_worker_ractor do
      executor = ActiveSupport::Executor.new
      executor.run!

      assert_equal 1, @recorder[:run_calls]
      assert_equal [:pool_a], ActiveSupport::IsolatedExecutionState[IES_KEY]
    end
  end

  def test_worker_branch_completes_with_parked_pools
    ActiveSupport::IsolatedExecutionState[IES_KEY] = [:pool_a]
    with_worker_ractor do
      ActiveSupport::Executor.new.complete!

      assert_equal [[:pool_a]], @recorder[:complete_args]
    end
  end

  def test_worker_complete_is_skipped_without_parked_pools
    ActiveSupport::IsolatedExecutionState.delete(IES_KEY)
    with_worker_ractor do
      ActiveSupport::Executor.new.complete!

      assert_empty @recorder[:complete_args]
    end
  end

  def test_worker_hook_failure_is_swallowed
    ::ActiveRecord::QueryCache::ExecutorHooks.define_singleton_method(:run) { raise "boom" }
    with_worker_ractor do
      executor = ActiveSupport::Executor.new
      executor.run!

      assert_equal 0, @recorder[:run_calls]
      assert_nil ActiveSupport::IsolatedExecutionState[IES_KEY]
    end
  end

  private

  def build_fake_ar
    ar = Module.new
    qc = Module.new
    hooks = fake_hooks
    qc.const_set(:ExecutorHooks, hooks)
    ar.const_set(:QueryCache, qc)
    ::Object.const_set(:ActiveRecord, ar)
  end

  def fake_hooks
    recorder = @recorder
    Module.new.tap do |hooks|
      hooks.define_singleton_method(:run) do
        recorder[:run_calls] += 1
        recorder[:run_pools]
      end
      hooks.define_singleton_method(:complete) do |pools|
        recorder[:complete_args] << pools
      end
    end
  end

  # Override Ractor.main? to simulate a worker Ractor (the patch branches on
  # it; the spec runs everything in the main Ractor). Restored in teardown.
  def with_worker_ractor
    Ractor.singleton_class.send(:alias_method, :rrs_spec_orig_main?, :main?)
    Ractor.singleton_class.send(:define_method, :main?) { false }
    yield
  ensure
    restore_real_ractor_main
  end

  def restore_real_ractor_main
    sc = Ractor.singleton_class
    if sc.method_defined?(:rrs_spec_orig_main?) || sc.private_method_defined?(:rrs_spec_orig_main?)
      sc.send(:alias_method, :main?, :rrs_spec_orig_main?)
      sc.send(:remove_method, :rrs_spec_orig_main?)
    end
  end

  def remove_const_tree
    ::Object.send(:remove_const, :ActiveRecord) if ::Object.const_defined?(:ActiveRecord)
  end
end
