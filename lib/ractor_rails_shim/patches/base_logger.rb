# frozen_string_literal: true

# RAILS_FEATURES row-134 follow-up / worker subscriber logging: patch the
# Base.logger class-attribute readers that Rails' LogSubscriber subclasses
# read, so worker Ractors resolve the LIVE per-worker logger instead of the
# frozen no-op (or nil) snapshot from SHAREABLE_FALLBACK.
#
# The per-concern LogSubscriber subclasses OVERRIDE the base
# ActiveSupport::LogSubscriber.logger (which _install_log_subscriber_patch
# already routes through IES) with their own readers:
#
#   ActiveRecord::LogSubscriber#logger     -> ActiveRecord::Base.logger    (class_attribute)
#   ActionController::LogSubscriber#logger -> ActionController::Base.logger(delegate -> config.logger)
#   ActionView::LogSubscriber#logger       -> ActionView::Base.logger      (class_attribute)
#   ActionMailer::LogSubscriber#logger     -> ActionMailer::Base.logger    (delegate -> config.logger)
#   ActiveJob::LogSubscriber#logger        -> ActiveJob::Base.logger       (cattr_accessor -> @@logger)
#   ActiveStorage::LogSubscriber#logger    -> ActiveStorage.logger         (mattr_accessor -> @@logger)
#
# In a frozen :ractor graph these resolve to the frozen no-op BroadcastLogger
# (logger IO was neutralized out of the app graph so make_shareable can't
# freeze $stdout/$stderr) or nil — so "Completed 200 OK in ...", AR SQL lines
# and enqueue/perform lines silently vanish from worker logs while
# "Started GET" (which reads Rails.logger directly) keeps working.
#
# Fix: string-eval'd singleton reader/writer overrides per Base class.
#   worker -> Rails.logger (the shim's IES-cached per-worker BroadcastLogger
#             -> $stderr), cached in IES under a per-class key. Explicit
#             Base.logger= writes in a worker round-trip through the same
#             per-class IES key.
#   main   -> the ORIGINAL machinery, called DIRECTLY (NOT via `super`):
#             the override replaces the original in the same singleton
#             class, so there is no super target — direct calls preserve
#             the exact semantics per mechanism:
#               class_attribute -> __class_attr_logger / =  (per-subclass
#                                  shadowing + ancestor walk intact)
#               delegate        -> config.logger / config.logger =
#               cattr/mattr     -> @@logger class variable
#
# Dispatch note: the dispatcher runs both pre-boot (install) and post-boot
# (make_app_shareable!) — framework constants like ActiveRecord::Base may
# not exist at the first dispatch, so completion is tracked PER TARGET (a
# later dispatch fills the missing ones).

module RactorRailsShim
  class << self
    # [const path, IES storage key, main-mode strategy]
    # :class_attr -> namespaced __class_attr_logger reader/writer
    # :delegate   -> config.logger / config.logger =
    # :class_var  -> @@logger class variable
    BASE_LOGGER_TARGETS = [
      ["::ActiveRecord::Base", :ractor_rails_shim_ar_base_logger, :class_attr],
      ["::ActionView::Base", :ractor_rails_shim_av_base_logger, :class_attr],
      ["::ActionController::Base", :ractor_rails_shim_ac_base_logger, :delegate],
      ["::ActionMailer::Base", :ractor_rails_shim_am_base_logger, :delegate],
      ["::ActiveJob::Base", :ractor_rails_shim_aj_base_logger, :class_var],
      ["::ActiveStorage", :ractor_rails_shim_as_module_logger, :class_var]
    ].freeze

    def _install_base_logger_patch
      _register_patch :base_logger, "8.1"
      # The color constants ActiveSupport::LogSubscriber#color reads while
      # rendering AR/view log lines (MODES/COLORS Hashes + the 10 ANSI
      # String constants) are main-created and unfrozen — worker reads raise
      # Ractor::IsolationError, which LogSubscriber#call rescues into
      # "Could not log ... event" (SQL lines vanish from worker logs).
      # Register them for the standard shareable-constants freeze (the
      # registration is string-based; the constants are frozen at
      # prepare_for_ractors!/make_app_shareable! time once they exist).
      %w[
        ActiveSupport::LogSubscriber::MODES
        ActiveSupport::LogSubscriber::COLORS
        ActiveSupport::LogSubscriber::BLACK
        ActiveSupport::LogSubscriber::RED
        ActiveSupport::LogSubscriber::GREEN
        ActiveSupport::LogSubscriber::YELLOW
        ActiveSupport::LogSubscriber::BLUE
        ActiveSupport::LogSubscriber::MAGENTA
        ActiveSupport::LogSubscriber::CYAN
        ActiveSupport::LogSubscriber::WHITE
        ActionController::LogSubscriber::INTERNAL_PARAMS
        ActiveRecord::LogSubscriber::IGNORE_PAYLOAD_NAMES
      ].each { |path| RactorRailsShim.shareable_constants << path }
      @base_logger_done ||= {}
      BASE_LOGGER_TARGETS.each do |const_path, key, strategy|
        next if @base_logger_done[key]
        next unless (klass = _load_base_const(const_path))
        _patch_base_logger(klass, key, strategy)
        @base_logger_done[key] = true
      end
    end

    private

    def _load_base_const(const_path)
      Object.const_get(const_path)
    rescue NameError
      nil
    end

    # One string-eval'd reader/writer pair per target. The main-mode fallback
    # branch is selected at PATCH time (strategy baked into the source), so
    # the hot path is allocation-free.
    def _patch_base_logger(klass, key, strategy)
      key_str = key.inspect
      main_reader =
        case strategy
        when :class_attr then "__class_attr_logger"
        when :delegate then "config.logger"
        when :class_var then '(class_variable_defined?("@@logger") ? class_variable_get("@@logger") : nil)'
        end
      main_writer =
        case strategy
        when :class_attr then "self.__class_attr_logger = val"
        when :delegate then "config.logger = val"
        when :class_var then 'class_variable_set("@@logger", val)'
        end

      klass.singleton_class.module_eval <<-RUBY, __FILE__, __LINE__ + 1
        def logger
          v = RactorRailsShim.storage[#{key_str}]
          return v unless v.nil?
          return nil if RactorRailsShim.storage.key?(#{key_str})

          if Ractor.main?
            #{main_reader}
          elsif defined?(::Rails) && ::Rails.respond_to?(:logger)
            # Worker: the shim's per-worker live BroadcastLogger -> $stderr
            # (Rails.logger's patched reader builds + caches it in IES).
            built = ::Rails.logger
            RactorRailsShim.storage[#{key_str}] = built if built
            built
          end
        end

        def logger=(val)
          RactorRailsShim.storage[#{key_str}] = val
          #{main_writer} if Ractor.main?
          val
        end
      RUBY

      # The INSTANCE-level logger delegate (AbstractController::Logger does
      # `delegate :logger, :logger=, to: :config` in its included block, so
      # every controller/mailer instance has its own reader/writer) resolves
      # config.logger DIRECTLY and bypasses the class-level override above.
      # Worker-side that reader hits the config fallback's frozen tagged main
      # logger — Rails 8.1's TaggedLogging::Formatter#tag_stack lazily sets
      # @thread_key on the formatter, and on a formatter frozen before that
      # first call the lazy assignment raises FrozenError (observed: POST with
      # a bad CSRF token -> protect_from_forgery's logger.warn -> FrozenError
      # -> 555). Route the instance reader through the same policy as the
      # class-level patch: worker -> the live per-worker Rails.logger (same
      # IES key, so both readers resolve the same instance), main -> the
      # original config.logger machinery called DIRECTLY (no super — the
      # delegate method it replaces lived in this same class).
      return unless strategy == :delegate
      klass.class_eval <<-RUBY, __FILE__, __LINE__ + 1
        def logger
          v = RactorRailsShim.storage[#{key_str}]
          return v unless v.nil?
          return nil if RactorRailsShim.storage.key?(#{key_str})
          return config.logger if Ractor.main?
          built = (defined?(::Rails) && ::Rails.respond_to?(:logger)) ? ::Rails.logger : nil
          RactorRailsShim.storage[#{key_str}] = built if built
          built
        end

        def logger=(val)
          RactorRailsShim.storage[#{key_str}] = val
          config.logger = val if Ractor.main?
          val
        end
      RUBY
    end
  end
end
