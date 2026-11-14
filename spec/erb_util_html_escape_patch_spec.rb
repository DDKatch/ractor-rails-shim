# frozen_string_literal: true

# Specs for the ERB::Util HTML-escape constant patch
# (patches/action_view.rb `_install_erb_util_html_escape_patch`). The text
# helpers (truncate/pluralize/highlight/excerpt) and safe_join escape through
# `ERB::Util.unwrapped_html_escape` / `html_escape_once`, which read the
# module constants `HTML_ESCAPE` and `HTML_ESCAPE_ONCE_REGEXP`. Unfrozen,
# a worker read raises Ractor::IsolationError ("can not access non-shareable
# objects in constant ERB::Util::HTML_ESCAPE by non-main Ractor") — observed
# with `highlight` in a :ractor worker (test-app row 100: truncate,
# pluralize and excerpt worked; highlight aborted). The patch registers both
# constants for the standard shareable-constants freeze; these specs pin the
# registration, the freeze result (shareable), and the worker-side read.
#
# Run: bundle exec ruby -Ilib -Ispec spec/erb_util_html_escape_patch_spec.rb

require "minitest/autorun"
require "erb"
require "active_support/core_ext/erb/util"
# html_escape_once returns an .html_safe String; the output-safety core ext
# is loaded by Rails app-side but not by this spec's minimal environment.
require "active_support/core_ext/string/output_safety"
require_relative "../lib/ractor_rails_shim/patches"

class ErbUtilHtmlEscapePatchSpec < Minitest::Spec
  PATHS = ["ERB::Util::HTML_ESCAPE", "ERB::Util::HTML_ESCAPE_ONCE_REGEXP"].freeze

  def test_install_registers_both_constants
    RactorRailsShim._install_erb_util_html_escape_patch
    PATHS.each { |path| assert_includes RactorRailsShim.shareable_constants, path }
  end

  def test_install_is_idempotent
    RactorRailsShim._install_erb_util_html_escape_patch
    before = PATHS.map { |path| RactorRailsShim.shareable_constants.count(path) }
    RactorRailsShim._install_erb_util_html_escape_patch
    after = PATHS.map { |path| RactorRailsShim.shareable_constants.count(path) }
    assert_equal before, after
  end

  def test_registered_constants_freeze_shareable_and_worker_readable
    PATHS.each { |path| RactorRailsShim.make_constant_shareable!(path) }
    assert Ractor.shareable?(::ERB::Util::HTML_ESCAPE)
    assert Ractor.shareable?(::ERB::Util::HTML_ESCAPE_ONCE_REGEXP)

    # A worker must be able to run the actual escape path end to end: both
    # constants are read inside `html_escape_once`.
    read_src = Ractor.make_shareable("::ERB::Util.html_escape_once('a b<c>')")
    assert_equal "a b&lt;c&gt;", Ractor.new(read_src) { |src| eval(src) }.value
  end
end
