# frozen_string_literal: true

# Patches for ActionView: LookupContext (default_formats defined via
# define_method(&block)), Template::Handlers, and PathRegistry.

module RactorRailsShim
  # Shareable, mutable module that holds compiled template methods
  # (e.g. `_app_views_...`). ActionView attaches compiled template methods to
  # `compiled_method_container`; the default returns a per-class container,
  # which isolates the shared application layout's compiled method to whichever
  # controller first rendered it (so other controllers raise NoMethodError on
  # the layout). Routing every view_context_class to this ONE shared module
  # makes compiled methods available to all controllers/workers. It is a plain
  # Module (shareable without freezing, so workers can still define methods on
  # it).
  SHAREABLE_COMPILED_MODULE = Module.new unless defined?(::RactorRailsShim::SHAREABLE_COMPILED_MODULE)

  # ActionView constants that need to be made shareable.
  SHAREABLE_CONSTANTS.concat([
    "ActionView::LookupContext::Accessors::DEFAULT_PROCS",
    "ActionView::Template::NONE",
    "ActionView::Template::Handlers::ERB::ENCODING_TAG",
    "ActionView::AbstractRenderer::RenderedTemplate::EMPTY_SPACER",
    "ActionView::Helpers::TagHelper::PRE_CONTENT_STRINGS",
    "ActionView::Helpers::AssetUrlHelper::ASSET_EXTENSIONS",
    "ActionView::Helpers::UrlHelper::BUTTON_TAG_METHOD_VERBS",
    "ActionView::Helpers::UrlHelper::STRINGIFIED_COMMON_METHODS"
  ])

  class << self
    # Patch `ActionView::Base.with_empty_template_cache` (action_view/base.rb:204)
    # to a block-free `def`. The original defines `compiled_method_container`
    # (instance + singleton) via `define_method(&block)` — an un-shareable Proc
    # compiled in the main Ractor that raises "defined with an un-shareable Proc
    # in a different Ractor" when a worker calls it. We also route compiled
    # template methods through ONE shared `SHAREABLE_COMPILED_MODULE` so the
    # `application` layout (and Devise shared partials) compile once and are
    # visible to every controller / worker Ractor.
    #
    # Installed EARLY via ActiveSupport.on_load(:action_view) (see core.rb
    # `install`) so it is in place before production eager load calls
    # `DetailsKey.view_context_class` -> `with_empty_template_cache`. Idempotent.
    def _install_with_empty_template_cache_patch
      return if @with_empty_template_cache_patched
      return unless defined?(::ActionView::Base) && Ractor.main?
      @with_empty_template_cache_patched = true
      _register_patch :with_empty_template_cache, "8.1"
      ::ActionView::Base.singleton_class.module_eval <<-RUBY, __FILE__, __LINE__ + 1
        def with_empty_template_cache
          subclass = Class.new(self) do
            include RactorRailsShim::SHAREABLE_COMPILED_MODULE
            def compiled_method_container
              RactorRailsShim::SHAREABLE_COMPILED_MODULE
            end
            def self.compiled_method_container
              RactorRailsShim::SHAREABLE_COMPILED_MODULE
            end
            def inspect
              "#<ActionView::Base:\#{'%#016x' % (object_id << 1)}>"
            end
          end
          subclass
        end
      RUBY
    end

    def _install_lookup_context_patch
      return if @lookup_context_patched
      @lookup_context_patched = true
      _register_patch :lookup_context, "8.1"
      return unless defined?(::ActionView::LookupContext)
      # Force autoload of the nested ActionView::Template constants that the
      # patched details_cache_key references (Template::Types,
      # TemplateDetails::Requested). Constants are global, so defining them
      # here (main ractor) makes them visible to worker ractors, which cannot
      # autoload. Without this, the first template render in a worker dies on
      # `NameError: uninitialized constant ActionView::Template::TemplateDetails`.
      if Ractor.main? && defined?(::ActionView::Template)
        ::ActionView::Template::Types rescue nil
        ::ActionView::TemplateDetails rescue nil
      end
      lc = ::ActionView::LookupContext
      key = :ractor_rails_shim_lookup_context_registered_details
      key_str = key.inspect
      lc.singleton_class.module_eval <<-RUBY, __FILE__, __LINE__ + 1
        def registered_details
          v = RactorRailsShim.storage[#{key_str}]
          return v unless v.nil?
          return nil if RactorRailsShim.storage.key?(#{key_str})
          if Ractor.main? && instance_variable_defined?(:@registered_details)
            @registered_details
          else
            RactorRailsShim::SHAREABLE_FALLBACK[#{key_str}] || []
          end
        end
        def registered_details=(val)
          RactorRailsShim.storage[#{key_str}] = val
          @registered_details = val if Ractor.main?
          val
        end
      RUBY
      CLASS_ATTRIBUTES << ["ActionView::LookupContext", :registered_details, key, []]

      # Redefine default_#{name} methods. register_detail (line 25 of
      # lookup_context.rb) defines these via Accessors.define_method(:"default_#{name}", &block)
      # — a Proc from the main ractor. Calling them from a worker raises
      # "defined with an un-shareable Proc in a different Ractor".
      # Trigger: when Accept: */* is sent, request.formats returns [Mime::ALL],
      # and LookupContext#formats= (the override at line 263) does
      # `values.concat(default_formats) if values.delete "*/*"` — Mime::ALL
      # compares == to "*/*", so delete removes it and default_formats is called.
      # Fix: call each block once in main, make the result shareable, and
      # redefine the method via string eval (no captured binding).
      accessors = ::ActionView::LookupContext::Accessors
      ::ActionView::LookupContext.registered_details.each do |name|
        block = accessors::DEFAULT_PROCS[name]
        next unless block
        begin
          value = block.call
        rescue StandardError
          next
        end
        begin
          value = Ractor.make_shareable(value)
        rescue StandardError
          value = value.dup.freeze rescue value
        end
        const_name = "SHIM_DEFAULT_#{name.upcase}_VALUE"
        verbose, $VERBOSE = $VERBOSE, nil
        accessors.const_set(const_name, value)
        $VERBOSE = verbose
        accessors.module_eval <<-RUBY, __FILE__, __LINE__ + 1
          def default_#{name}
            ::ActionView::LookupContext::Accessors::#{const_name}
          end
        RUBY
      end

      # Patch ActionView::Rendering::ClassMethods#view_context_class to read
      # from a shareable registry (populated in main) instead of building via
      # Class.new{...} blocks (un-shareable Proc from a worker). The built
      # class is made shareable; workers read it via the registry.
      if defined?(::ActionView::Rendering::ClassMethods)
        rcm = ::ActionView::Rendering::ClassMethods

        # `ActionView::Base.with_empty_template_cache` is patched separately and
        # EARLY (see _install_with_empty_template_cache_patch, installed via
        # ActiveSupport.on_load(:action_view) before eager load) because the
        # framework's original uses `define_method(:compiled_method_container)
        # { subclass }` — a block/Proc captured in the main Ractor that raises
        # "defined with an un-shareable Proc in a different Ractor" when a
        # worker calls it. In production `DetailsKey.view_context_class` calls
        # with_empty_template_cache during eager load, so the patch MUST be in
        # place before then.
        _install_with_empty_template_cache_patch if defined?(::ActionView::Base)

        # Build the per-controller view_context_class registry in main. We call
        # the ORIGINAL build_view_context_class directly (bypassing Rails'
        # inherit_view_context_class? short-circuit, which otherwise makes
        # subclasses reuse ActionController::Base's class built with a nil
        # `_routes` and thus NO route url_helpers). `routes` is forced to the
        # shareable Rails.application.routes when the controller's own `_routes`
        # is nil, so named helpers (new_post_path, etc.) are always present.
        if Ractor.main?
          registry = {}
          ::AbstractController::Base.descendants.each do |ctrl|
            routes = ctrl.respond_to?(:_routes) ? ctrl._routes : nil
            routes = ::Rails.application.routes if routes.nil? && ::Rails.respond_to?(:application) && ::Rails.application
            vcc = rcm.instance_method(:build_view_context_class).bind_call(ctrl, ::ActionView::LookupContext::DetailsKey.view_context_class, ctrl.respond_to?(:supports_path?) ? ctrl.supports_path? : true, routes, ctrl.respond_to?(:_helpers) ? ctrl._helpers : nil)
            registry[ctrl] = vcc if vcc
          rescue StandardError
            # skip controllers that can't build (e.g. abstract)
          end
          registry.delete_if { |_, v| v.nil? }
          registry.freeze
          begin
            Ractor.make_shareable(registry)
            self._view_context_registry = registry
          rescue StandardError
            # If the registry can't be made shareable, leave it — workers fall
            # back to the empty-cache base.
          end
        end

        rcm.module_eval <<-RUBY, __FILE__, __LINE__ + 1
          def view_context_class
            return @view_context_class if Ractor.main? && instance_variable_defined?(:@view_context_class) && @view_context_class

            if Ractor.main?
              @view_context_class ||= build_view_context_class(
                ActionView::LookupContext::DetailsKey.view_context_class,
                supports_path?,
                _routes,
                _helpers
              )
              return @view_context_class
            end

            # Worker Ractor. The frozen shared controller class carries a
            # memoized @view_context_class built in main (in the registry) with
            # its proper route url_helpers + controller helpers. Look it up by
            # controller class; fall back to the shareable fallback class (built
            # in main with Rails.application.routes) for any controller not
            # present in the registry at prepare time.
            vcc = RactorRailsShim._view_context_registry[self]
            return vcc if vcc
            RactorRailsShim._view_context_fallback
          end

          # `inherit_view_context_class?` (action_view/rendering.rb:52) compares
          # `superclass._helpers` — and `_helpers` is defined via a block
          # (redefine_singleton_method) that cannot run in a worker Ractor
          # ("defined with an un-shareable Proc in a different Ractor"). Return
          # false so each controller builds its own view_context_class (the
          # normal Rails behaviour whenever _routes/_helpers differ), avoiding
          # the `_helpers` comparison entirely. Behaviour is identical in the
          # main Ractor (the inherited class would be equivalent).
          def inherit_view_context_class?
            false
          end
        RUBY
      end
      vcc_key = :ractor_rails_shim_lookup_context_view_context_class
      vcc_key.inspect
      CLASS_ATTRIBUTES << ["ActionView::LookupContext::DetailsKey", :view_context_class, vcc_key, nil]
      # Build it now in main and stash in IES so the fallback builder picks it up.
      if Ractor.main? && defined?(::ActionView::Base)
        RactorRailsShim.storage[vcc_key] = ::ActionView::LookupContext::DetailsKey.view_context_class
        # Shareable fallback view_context_class for any controller not present in
        # the registry at prepare time. Subclasses ActionView::Base, so it
        # inherits the per-class compiled_method_container (self.class) and the
        # route url_helpers. build_view_context_class is a ClassMethods method on
        # controllers, so invoke it via the unbound method bound to
        # ActionController::Base.
        fallback = rcm.instance_method(:build_view_context_class).bind_call(::ActionController::Base, ::ActionView::LookupContext::DetailsKey.view_context_class, true, (defined?(::Rails) && ::Rails.respond_to?(:application) && ::Rails.application) ? ::Rails.application.routes : nil, nil)
        fallback = _swallow("make view context fallback shareable") { Ractor.make_shareable(fallback) }
        self._view_context_fallback = fallback
      end

      dk = ::ActionView::LookupContext::DetailsKey
      dk_key = :ractor_rails_shim_lookup_context_details_keys
      dc_key = :ractor_rails_shim_lookup_context_digest_cache
      dk_key_str = dk_key.inspect
      dc_key_str = dc_key.inspect
      vcc_key_str2 = vcc_key.inspect
      dk.singleton_class.module_eval <<-RUBY, __FILE__, __LINE__ + 1
        def view_context_class
          v = RactorRailsShim.storage[#{vcc_key_str2}]
          return v unless v.nil?
          return nil if RactorRailsShim.storage.key?(#{vcc_key_str2})
          if Ractor.main? && instance_variable_defined?(:@view_context_class)
            v = @view_context_class
            RactorRailsShim.storage[#{vcc_key_str2}] = v
            v
          else
            RactorRailsShim::SHAREABLE_FALLBACK[#{vcc_key_str2}]
          end
        end
        def details_keys
          v = RactorRailsShim.storage[#{dk_key_str}]
          return v if v
          if Ractor.main? && instance_variable_defined?(:@details_keys)
            v = @details_keys
          else
            v = Concurrent::Map.new
          end
          RactorRailsShim.storage[#{dk_key_str}] = v
          v
        end
        def digest_cache(details)
          dc = (RactorRailsShim.storage[#{dc_key_str}] ||= Concurrent::Map.new)
          dc[details_cache_key(details)] ||= Concurrent::Map.new
        end
        def details_cache_key(details)
          details_keys.fetch(details) do
            if formats = details[:formats]
              unless ::ActionView::Template::Types.valid_symbols?(formats)
                details = details.dup
                details[:formats] &= ::ActionView::Template::Types.symbols
              end
            end
            details_keys[details] ||= ::ActionView::TemplateDetails::Requested.new(**details)
          end
        end
      RUBY
    end

    def _install_template_handlers_patch
      return if @template_handlers_patched
      @template_handlers_patched = true
      _register_patch :template_handlers, "8.1"
      return unless defined?(::ActionView::Template::Handlers)
      # Eager-load the handler classes in main so workers don't need to
      # autoload them (workers can't autoload).
      if Ractor.main?
        ::ActionView::Template::Handlers::Raw rescue nil
        ::ActionView::Template::Handlers::ERB rescue nil
        ::ActionView::Template::Handlers::Html rescue nil
        ::ActionView::Template::Handlers::Builder rescue nil
      end
      h = ::ActionView::Template::Handlers
      th_key = :ractor_rails_shim_av_template_handlers
      dth_key = :ractor_rails_shim_av_default_template_handlers
      th_key_str = th_key.inspect
      dth_key.inspect
      # The handler registry lives in class variables (@@template_handlers,
      # @@default_template_handlers, @@template_extensions) whose values are
      # mutable Hashes holding handler instances — and an unshareable `:ruby`
      # lambda. A worker Ractor cannot read these class vars. Route the
      # registry through IsolatedExecutionState: each Ractor builds its own
      # handler map (the defaults are deterministic), and in main we seed from
      # the live class var (capturing any custom handlers gems registered at
      # boot). The `:ruby` lambda makes the map unshareable, so the old
      # SHAREABLE_FALLBACK approach (which skips unshareable values) left
      # workers with an empty map. These are instance methods (Handlers is
      # extended into ActionView::Template, and the render path calls them on
      # the Template instance), so they must be defined on the module itself,
      # not just the singleton class.
      h.module_eval <<-RUBY, __FILE__, __LINE__ + 1
        def self._ractor_rails_shim_handlers
          map = RactorRailsShim.storage[#{th_key_str}]
          return map unless map.nil?
          if Ractor.main?
            cv = class_variable_get(:@@template_handlers) rescue nil
            cv = nil if cv && cv.empty?
            if cv
              RactorRailsShim.storage[#{th_key_str}] = cv
              return cv
            end
          end
          built = {
            raw: ::ActionView::Template::Handlers::Raw.new,
            erb: ::ActionView::Template::Handlers::ERB.new,
            html: ::ActionView::Template::Handlers::Html.new,
            builder: ::ActionView::Template::Handlers::Builder.new,
            ruby: ->(_, source) { source },
          }
          RactorRailsShim.storage[#{th_key_str}] = built
          built
        end

        def self._ractor_rails_shim_persist(map)
          RactorRailsShim.storage[#{th_key_str}] = map
          class_variable_set(:@@template_handlers, map) if Ractor.main?
        end

        def self.extensions
          self._ractor_rails_shim_handlers.keys
        end

        def registered_template_handler(extension)
          extension && ::ActionView::Template::Handlers._ractor_rails_shim_handlers[extension.to_sym]
        end

        def handler_for_extension(extension)
          registered_template_handler(extension) || ::ActionView::Template::Handlers::ERB.new
        end

        def template_handler_extensions
          ::ActionView::Template::Handlers._ractor_rails_shim_handlers.keys.map(&:to_s).sort
        end

        def register_template_handler(*extensions, handler)
          map = ::ActionView::Template::Handlers._ractor_rails_shim_handlers.dup
          extensions.each { |ext| map[ext.to_sym] = handler }
          ::ActionView::Template::Handlers._ractor_rails_shim_persist(map)
        end

        def unregister_template_handler(*extensions)
          map = ::ActionView::Template::Handlers._ractor_rails_shim_handlers.dup
          extensions.each { |ext| map.delete(ext.to_sym) }
          ::ActionView::Template::Handlers._ractor_rails_shim_persist(map)
        end

        def register_default_template_handler(extension, klass)
          register_template_handler(extension, klass)
        end
      RUBY
    end

    # Patch ActionView::PathRegistry to not read its raw class ivars
    # (@view_paths_by_class, @file_system_resolvers) from a worker Ractor.
    # These are populated at boot (view paths registered by the app). For a
    # frozen shared app they're read-only; workers read them via the shareable
    # fallback (built from main's values, made shareable). `get_view_paths` is
    # called per-request during view lookup; `all_file_system_resolvers` is
    # called by the exception backtrace builder.
    def _install_path_registry_patch
      return if @path_registry_patched
      @path_registry_patched = true
      _register_patch :path_registry, "8.1"
      return unless defined?(::ActionView::PathRegistry)
      pr = ::ActionView::PathRegistry
      vpc_key = :ractor_rails_shim_path_registry_view_paths_by_class
      fsr_key = :ractor_rails_shim_path_registry_file_system_resolvers
      vpc_key_str = vpc_key.inspect
      fsr_key_str = fsr_key.inspect
      pr.singleton_class.module_eval <<-RUBY, __FILE__, __LINE__ + 1
        # View paths are keyed by CLASS NAME (not the class object). In
        # ractor mode the worker Ractors rebind the app's constants into their
        # own namespace, so a worker's controller class is a DIFFERENT object
        # than the one used as the key in the main Ractor — keying by the
        # (stable) class name makes the shareable fallback resolve correctly
        # across that rebinding. A nil class (end of the ancestor walk)
        # terminates the recursion instead of calling #superclass on nil.
        def get_view_paths(klass)
          return [] if klass.nil?
          name = klass.respond_to?(:name) ? klass.name : nil
          h = RactorRailsShim.storage[#{vpc_key_str}]
          h = (Ractor.main? ? (instance_variable_defined?(:@view_paths_by_class) ? instance_variable_get(:@view_paths_by_class) : {}) : RactorRailsShim::SHAREABLE_FALLBACK[#{vpc_key_str}]) if h.nil?
          return h[name] if name && h.key?(name)
          get_view_paths(klass.superclass)
        end

        def set_view_paths(klass, paths)
          name = klass.respond_to?(:name) ? klass.name : nil
          return unless name
          h = RactorRailsShim.storage[#{vpc_key_str}]
          if h.nil?
            # Adopt any class-ivar entries Rails populated with Class-object keys
            # before this patch installed, re-keying them by (stable) class NAME
            # so the shareable fallback resolves across worker rebinding (a
            # worker's controller class is a different object than main's).
            h = {}
            if Ractor.main? && instance_variable_defined?(:@view_paths_by_class)
              old = instance_variable_get(:@view_paths_by_class)
              old.each do |k, v|
                nk = k.respond_to?(:name) ? k.name : k
                h[nk] = v if nk
              end
            end
            RactorRailsShim.storage[#{vpc_key_str}] = h
          end
          h[name] = paths
          instance_variable_set(:@view_paths_by_class, h) if Ractor.main?
        end

        def all_file_system_resolvers
          h = RactorRailsShim.storage[#{fsr_key_str}]
          h = (Ractor.main? ? (instance_variable_defined?(:@file_system_resolvers) ? instance_variable_get(:@file_system_resolvers) : {}) : RactorRailsShim::SHAREABLE_FALLBACK[#{fsr_key_str}]) if h.nil?
          h.values
        end

        # all_resolvers reads @view_paths_by_class directly (an unshareable
        # class ivar), which raises Ractor::IsolationError in a worker Ractor
        # and is hit while building an exception backtrace (masking the real
        # error). Route it through IES + the shareable fallback like the
        # other PathRegistry accessors.
        def all_resolvers
          h = RactorRailsShim.storage[#{vpc_key_str}]
          h = (Ractor.main? ? (instance_variable_defined?(:@view_paths_by_class) ? instance_variable_get(:@view_paths_by_class) : {}) : RactorRailsShim::SHAREABLE_FALLBACK[#{vpc_key_str}]) if h.nil?
          resolvers = [all_file_system_resolvers]
          resolvers.concat h.values.map(&:to_a)
          resolvers.flatten.uniq
        end
      RUBY
      if Ractor.main?
        # Rails populates @view_paths_by_class with Class-object keys (via the
        # original set_view_paths, which runs before this patch installs). Re-key
        # by (stable) class NAME so the shareable fallback resolves across worker
        # constant rebinding (a worker's controller class is a different object
        # than main's). @file_system_resolvers is already keyed by path string.
        if pr.instance_variable_defined?(:@view_paths_by_class)
          old = pr.instance_variable_get(:@view_paths_by_class)
          rekeyed = {}
          old.each do |k, v|
            nk = k.respond_to?(:name) ? k.name : k
            rekeyed[nk] = v if nk
          end
          pr.instance_variable_set(:@view_paths_by_class, rekeyed)
        end
      end
      # Register so the fallback builder captures + shares these.
      CLASS_ATTRIBUTES << ["ActionView::PathRegistry", :view_paths_by_class, vpc_key, {}]
      CLASS_ATTRIBUTES << ["ActionView::PathRegistry", :file_system_resolvers, fsr_key, {}]
    end

    # Patch ActionView::FileSystemResolver#_find_all. The original reads the
    # resolver's `@unbound_templates` cache, which `make_app_shareable!`
    # rewrites from a Concurrent::Map into a frozen Hash (Concurrent::Map
    # refuses #freeze). The original then calls `cache.compute_if_absent`
    # (a Concurrent::Map API) on it, which a frozen Hash lacks -> NoMethodError
    # in a worker Ractor. Route the per-virtual-path cache through
    # IsolatedExecutionState instead: each Ractor builds its own mutable Hash
    # (deterministic from disk via `unbound_templates_from_path`), so the
    # frozen shareable app graph is never mutated.
    def _install_action_view_resolver_patch
      return if @action_view_resolver_patched
      @action_view_resolver_patched = true
      _register_patch :action_view_resolver, "8.1"
      return unless defined?(::ActionView::FileSystemResolver)
      # @unbound_templates is a Concurrent::Map (resolver.rb). Ractor.make_shareable!
      # cannot freeze a Concurrent::Map ("undefined method 'freeze' for an
      # instance of Concurrent::Map"), so the entire view_paths PathSet fails to
      # become shareable and workers fall back to an EMPTY view-path Hash -> every
      # request renders "No template found". The per-virtual-path lookup cache is
      # already routed through IsolatedExecutionState by the _find_all patch
      # below, so @unbound_templates is never read at request time. Replace it
      # with a plain (freezable) Hash so make_shareable! can deep-freeze each
      # resolver and the PathSet becomes shareable across Ractors.
      ::ActionView::FileSystemResolver.module_eval <<-RUBY, __FILE__, __LINE__ + 1
        def initialize(path)
          raise ArgumentError, "path already is a Resolver class" if path.is_a?(::ActionView::Resolver)
          @unbound_templates = {}
          @path_parser = ::ActionView::Resolver::PathParser.new
          @path = ::File.expand_path(path)
          super()
        end
      RUBY
      if Ractor.main?
        # The resolvers already created during boot live in the PathRegistry's
        # @view_paths_by_class / @file_system_resolvers class ivars (keyed by
        # class name). They were built with the original initialize, so their
        # @unbound_templates is a Concurrent::Map. Convert every such resolver
        # to a plain (freezable) Hash so make_app_shareable! can deep-freeze the
        # PathSet and workers get a non-empty view-path fallback.
        resolvers = []
        if ::ActionView::PathRegistry.instance_variable_defined?(:@view_paths_by_class)
          ::ActionView::PathRegistry.instance_variable_get(:@view_paths_by_class).each_value do |ps|
            resolvers.concat(ps.to_a) if ps.respond_to?(:to_a)
          end
        end
        if ::ActionView::PathRegistry.instance_variable_defined?(:@file_system_resolvers)
          ::ActionView::PathRegistry.instance_variable_get(:@file_system_resolvers).each_value do |v|
            resolvers.concat(v.to_a) if v.respond_to?(:to_a)
          end
        end
        converted = 0
        resolvers.uniq.each do |r|
          if r.instance_variable_defined?(:@unbound_templates) &&
              r.instance_variable_get(:@unbound_templates).is_a?(::Concurrent::Map)
            r.instance_variable_set(:@unbound_templates, {})
            converted += 1
          end
        end
      end
      # Eager-load nested constants referenced below (workers can't autoload).
      if Ractor.main?
        ::ActionView::TemplateDetails rescue nil
        ::ActionView::TemplatePath rescue nil
      end
      ::ActionView::FileSystemResolver.module_eval <<-RUBY, __FILE__, __LINE__ + 1
        def _find_all(name, prefix, partial, details, key, locals)
          requested_details = key || ::ActionView::TemplateDetails::Requested.new(**details)
          virtual = ::ActionView::TemplatePath.virtual(name, prefix, partial)
          # Key the cache by resolver path AND virtual path: each resolver
          # (app/views, each gem) has its own @path and its own templates.
          # Keying only by virtual path would let the first resolver poison
          # the cache for all others (e.g. app/views caches [] for
          # devise/sessions/new, hiding the template that lives in the
          # devise gem resolver).
          cache = (RactorRailsShim.storage[:ractor_rails_shim_resolver_cache] ||= {})
          cache_key = [@path, virtual]
          unbound_templates =
            if cache.key?(cache_key)
              cache[cache_key]
            else
              path = ::ActionView::TemplatePath.build(name, prefix, partial)
              tmpls = unbound_templates_from_path(path)
              cache[cache_key] = tmpls
              tmpls
            end
          filter_and_sort_by_details(unbound_templates, requested_details).map do |unbound_template|
            unbound_template.bind_locals(locals)
          end
        end
      RUBY

      # Patch ActionView::Resolver::PathParser#parse. The resolver's
      # @path_parser instance is part of the shareable app graph frozen by
      # make_app_shareable!, and the original method memoizes its compiled
      # regex in `@regex ||= build_path_regex` — assigning @regex on a frozen
      # object raises FrozenError in a worker Ractor. Route the memoization
      # through IsolatedExecutionState keyed by the parser's object_id, so each
      # Ractor compiles its own regex once without mutating the frozen object.
      if defined?(::ActionView::Resolver::PathParser)
        pp = ::ActionView::Resolver::PathParser
        pp_key = :ractor_rails_shim_path_parser_regex
        pp_key_str = pp_key.inspect
        pp.module_eval <<-RUBY, __FILE__, __LINE__ + 1
          def parse(path)
            regex = RactorRailsShim.storage[:"#{pp_key_str}_\#{object_id}"] ||= build_path_regex
            match = regex.match(path)
            path = ::ActionView::TemplatePath.build(match[:action], match[:prefix] || "", !!match[:partial])
            details = ::ActionView::TemplateDetails.new(
              match[:locale]&.to_sym,
              match[:handler]&.to_sym,
              match[:format]&.to_sym,
              match[:variant]&.to_sym
            )
            ::ActionView::Resolver::PathParser::ParsedPath.new(path, details)
          end
        RUBY
      end
    end

    # Patch ActionView::AbstractRenderer::ObjectRendering#partial_path. The
    # original reads `PREFIXED_PARTIAL_NAMES` — a `Concurrent::Map` constant
    # (nested Concurrent::Maps) — and writes a nested entry via
    # `PREFIXED_PARTIAL_NAMES[@context_prefix][path] ||= ...`. Concurrent::Map
    # is intrinsically unshareable (it refuses #freeze), so a worker Ractor
    # cannot read the constant NOR write to it. Redefine the method to use a
    # per-Ractor Hash via IsolatedExecutionState (each Ractor builds its own
    # cache from `merge_prefix_into_object_path`, which is deterministic).
    def _install_action_view_partial_path_patch
      return if @action_view_partial_path_patched
      @action_view_partial_path_patched = true
      _register_patch :action_view_partial_path, "8.1"
      return unless defined?(::ActionView::AbstractRenderer)
      ::ActionView::AbstractRenderer::ObjectRendering.module_eval <<-RUBY, __FILE__, __LINE__ + 1
        def partial_path(object, view)
          object = object.to_model if object.respond_to?(:to_model)
          path = if object.respond_to?(:to_partial_path)
            object.to_partial_path
          else
            raise ArgumentError.new("\#{object.inspect}' is not an ActiveModel-compatible object. It must implement #to_partial_path.")
          end
          if view.prefix_partial_path_with_controller_namespace
            cache = (RactorRailsShim.storage[:ractor_rails_shim_prefixed_partial_names] ||= {})
            cache[@context_prefix] ||= {}
            cache[@context_prefix][path] ||= merge_prefix_into_object_path(@context_prefix, path.dup)
          else
            path
          end
        end
      RUBY
    end

    # Patch ActionView::Helpers::Tags::TextField.field_type (and the subclasses
    # EmailField/PasswordField/... that inherit it). The original memoizes its
    # computed String in a lazy class ivar (`@field_type ||= name...`). The
    # class ivar is per-subclass and unshareable-writable from a worker Ractor.
    # Route the cache through IsolatedExecutionState keyed by the class name so
    # each Ractor builds its own copy; the computation is deterministic.
    def _install_action_view_field_type_patch
      return if @action_view_field_type_patched
      @action_view_field_type_patched = true
      _register_patch :action_view_field_type, "8.1"
      return unless defined?(::ActionView::Helpers::Tags::TextField)
      tf = ::ActionView::Helpers::Tags::TextField
      tf.singleton_class.module_eval <<-RUBY, __FILE__, __LINE__ + 1
        def field_type
          key = :"ractor_rails_shim_field_type_\#{name}"
          v = RactorRailsShim.storage[key]
          return v if v
          ft = name.split("::").last.sub("Field", "").downcase
          RactorRailsShim.storage[key] = ft
          ft
        end
      RUBY
    end

    # Same class-ivar lazy memo as Tags::TextField.field_type, but for
    # Tags::DateSelect.select_type (`@select_type ||= name...` on the class
    # singleton). A worker rendering `date_select` in a form hits the memo
    # write on the (frozen) DateSelect class → IsolationError. Route through
    # the per-Ractor storage; DatetimeSelect/TimeSelect inherit the patched
    # singleton so they are covered too.
    def _install_action_view_select_type_patch
      return if @action_view_select_type_patched
      @action_view_select_type_patched = true
      _register_patch :action_view_select_type, "8.1"
      return unless defined?(::ActionView::Helpers::Tags::DateSelect)
      ds = ::ActionView::Helpers::Tags::DateSelect
      ds.singleton_class.module_eval <<-RUBY, __FILE__, __LINE__ + 1
        def select_type
          key = :"ractor_rails_shim_select_type_\#{name}"
          v = RactorRailsShim.storage[key]
          return v if v
          st = name.split("::").last.sub("Select", "").downcase
          RactorRailsShim.storage[key] = st
          st
        end
      RUBY
    end

    # DateTimeSelector defines its per-component attribute readers via
    # `%w( sec min hour day month year ).each { define_method(method) do ... end }`
    # (date_helper.rb, class body). `define_method` with a block compiles the
    # body as a Proc in the main Ractor; calling `day` (etc.) from a worker
    # raises "defined with an un-shareable Proc in a different Ractor" (hit by
    # every `date_select` / `datetime_select` render, e.g. select_day calling
    # `build_day_options(day)`). Redefine all six as plain string-eval'd defs
    # with identical semantics. Render-time-only usage, so a prepare-time
    # install (post-boot) is safe — no class-body-time calls.
    def _install_action_view_datetime_selector_patch
      return if @action_view_datetime_selector_patched
      @action_view_datetime_selector_patched = true
      _register_patch :action_view_datetime_selector, "8.1"
      return unless defined?(::ActionView::Helpers::DateTimeSelector)
      dts = ::ActionView::Helpers::DateTimeSelector
      dts.class_eval <<-RUBY, __FILE__, __LINE__ + 1
        %w( sec min hour day month year ).each do |method|
          msym = method.to_sym.inspect
          class_eval(<<~DEF, __FILE__, __LINE__ + 1)
            def \#{method}
              case @datetime
              when Hash then @datetime[\#{msym}]
              when Numeric then @datetime
              when nil then nil
              else @datetime.send(\#{msym})
              end
            end
          DEF
        end
      RUBY
    end

    # Patch ERB::Util's HTML-escape tables for worker Ractors. Text helpers
    # (truncate/pluralize/highlight/excerpt) and safe_join escape through
    # `ERB::Util.unwrapped_html_escape` / `html_escape_once`, which read the
    # module constants `HTML_ESCAPE` (a plain, unfrozen Hash literal —
    # activesupport core_ext/erb/util.rb never freezes it) and
    # `HTML_ESCAPE_ONCE_REGEXP`. A worker reading an unfrozen main-created
    # constant raises Ractor::IsolationError ("can not access non-shareable
    # objects in constant ERB::Util::HTML_ESCAPE by non-main Ractor") —
    # observed with highlight() in a worker (row 100: truncate/pluralize/
    # excerpt worked; highlight aborted). Register both constants for the
    # standard shareable-constants freeze: after prepare_for_ractors!/
    # make_app_shareable! they are frozen + Ractor.make_shareable, so every
    # Ractor reads the same objects. Main keeps using the SAME frozen objects
    # (escapes never mutate the tables), so main-mode behaviour is identical.
    def _install_erb_util_html_escape_patch
      return if @erb_util_html_escape_patched
      @erb_util_html_escape_patched = true
      _register_patch :erb_util_html_escape, "8.1"
      return unless defined?(::ERB::Util)
      %w[
        ERB::Util::HTML_ESCAPE
        ERB::Util::HTML_ESCAPE_ONCE_REGEXP
      ].each { |path| RactorRailsShim.shareable_constants << path }
    end

    # Patch ActionView::Helpers::OutputSafetyHelper#safe_join. Its default
    # separator parameter is `sep = $,` — a reference to the `$` global, which a
    # worker Ractor cannot read (Ractor::IsolationError: can not access global
    # variable $,). The `$` global is nil in every normal Rails process, so
    # defaulting to nil reproduces the identical behaviour without touching the
    # global.
    def _install_action_view_safe_join_patch
      return if @action_view_safe_join_patched
      @action_view_safe_join_patched = true
      _register_patch :action_view_safe_join, "8.1"
      return unless defined?(::ActionView::Helpers::OutputSafetyHelper)
      ::ActionView::Helpers::OutputSafetyHelper.module_eval <<-RUBY, __FILE__, __LINE__ + 1
        def safe_join(array, sep = nil)
          sep = ERB::Util.unwrapped_html_escape(sep)
          array.flatten.map! { |i| ERB::Util.unwrapped_html_escape(i) }.join(sep).html_safe
        end
      RUBY
    end

    # ActionView::Helpers::SanitizeHelper::ClassMethods memoizes its sanitizer
    # instances as class ivars on the (shared, frozen) module
    # (@safe_list_sanitizer / @full_sanitizer / @link_sanitizer). A non-main
    # worker Ractor cannot set an ivar on a class/module defined in the main
    # Ractor, so `sanitize` / `simple_format` raise
    # "can not set instance variables of classes/modules by non-main Ractors".
    # Route the memoization through a per-worker cache (Ractor.current) and
    # build the sanitizer lazily inside the worker — the value never has to
    # cross the Ractor boundary, so no shareability gymnastics are needed.
    def _install_action_view_sanitize_patch
      return if @action_view_sanitize_patched
      @action_view_sanitize_patched = true
      _register_patch :action_view_sanitize, "8.1"
      return unless defined?(::ActionView::Helpers::SanitizeHelper::ClassMethods)

      mod = ::ActionView::Helpers::SanitizeHelper::ClassMethods
      mod.module_eval do
        def safe_list_sanitizer
          Ractor.current[:__rrs_safe_list_sanitizer__] ||= sanitizer_vendor.safe_list_sanitizer.new
        end

        def full_sanitizer
          Ractor.current[:__rrs_full_sanitizer__] ||= sanitizer_vendor.full_sanitizer.new
        end

        def link_sanitizer
          Ractor.current[:__rrs_link_sanitizer__] ||= sanitizer_vendor.link_sanitizer.new
        end
      end
    end

    # Loofah (pulled in by rails-html-sanitizer for `sanitize` / `simple_format`)
    # memoizes `@document_klass` on its shared DocumentFragment classes. A
    # worker Ractor cannot set an ivar on a class defined in the main Ractor,
    # so fragment parsing raises "can not set instance variables of
    # classes/modules by non-main Ractors". Route the memoization through
    # Ractor.current (keyed by the fragment class) instead.
    def _install_loofah_patch
      return if @loofah_patched
      @loofah_patched = true
      _register_patch :loofah_document_klass, "8.1"
      return unless defined?(::Loofah::HtmlFragmentBehavior::ClassMethods)

      mod = ::Loofah::HtmlFragmentBehavior::ClassMethods
      mod.module_eval do
        def document_klass
          store = (Ractor.current[:__rrs_loofah_doc_klass__] ||= {})
          store[object_id] ||=
            if Loofah.html5_support? && self == Loofah::HTML5::DocumentFragment
              Loofah::HTML5::Document
            elsif self == Loofah::HTML4::DocumentFragment
              Loofah::HTML4::Document
            else
              raise ArgumentError, "unexpected class: #{self}"
            end
        end
      end
    end

    # Patch ActionView::Digestor.digest. The double-checked-locking idiom reads
    # the @@digest_mutex class variable — a Ruby-level class-variable read that
    # a non-main Ractor cannot perform ("can not access class variables from
    # non-main Ractors"). Reached from workers once `perform_caching` resolves
    # worker-side (the `config` fallback fix): the `cache` view helper takes
    # the digest path (cache_fragment_name -> digest_path_from_template ->
    # Digestor.digest). The mutex only guards the per-lookup_context
    # digest_cache write; each Ractor's digest_cache is already ractor-local
    # (see _install_lookup_context_patch), so a per-Ractor Mutex (lazily
    # created in IES storage) reproduces the semantics exactly. The rest of
    # the body mirrors digestor.rb verbatim (tree/TemplatePath resolve in the
    # singleton; logger goes through the patched ActionView::Base.logger).
    def _install_digestor_patch
      return if @digestor_patched
      @digestor_patched = true
      _register_patch :action_view_digestor, "8.1"
      return unless defined?(::ActionView::Digestor)
      ::ActionView::Digestor.singleton_class.module_eval <<-RUBY, __FILE__, __LINE__ + 1
        def digest(name:, format: nil, finder:, dependencies: nil)
          if dependencies.nil? || dependencies.empty?
            cache_key = "\#{name}.\#{format}"
          else
            dependencies_suffix = dependencies.flatten.tap(&:compact!).join(".")
            cache_key = "\#{name}.\#{format}.\#{dependencies_suffix}"
          end

          # Per-Ractor replacement for the @@digest_mutex class variable.
          lock = (RactorRailsShim.storage[:ractor_rails_shim_digest_mutex] ||= Mutex.new)

          # this is a correctly done double-checked locking idiom
          # (Concurrent::Map's lookups have volatile semantics)
          finder.digest_cache[cache_key] || lock.synchronize do
            finder.digest_cache.fetch(cache_key) do # re-check under lock
              path = ::ActionView::TemplatePath.parse(name)
              root = tree(path.to_s, finder, path.partial?)
              dependencies.each do |injected_dep|
                root.children << ::ActionView::Digestor::Injected.new(injected_dep, nil, nil)
              end if dependencies
              finder.digest_cache[cache_key] = root.digest(finder)
            end
          end
        end
      RUBY
    end

    # Patch ActionView::DependencyTracker. Its @trackers registry is a
    # Concurrent::Map (unshareable Mutex inside) stored as a MODULE ivar —
    # a worker reading `@trackers` raises "can not get unshareable values
    # from instance variables of classes/modules". Reached from workers via
    # the digest path (Digestor.tree -> DependencyTracker.find_dependencies).
    # The map is written only during boot (register_tracker), so at install
    # time we snapshot it into the shareable constant
    # ACTION_VIEW_DEPENDENCY_TRACKERS (handler -> tracker class or the
    # arity-wrapping lambda; both shareable — Modules are, and the lambda's
    # self is the DependencyTracker module). find_dependencies reads the
    # snapshot; register_tracker/remove_tracker keep @trackers in sync and
    # re-snapshot so late boot registrations are not lost.
    def _install_dependency_tracker_patch
      return if @dependency_tracker_patched
      @dependency_tracker_patched = true
      _register_patch :action_view_dependency_tracker, "8.1"
      return unless defined?(::ActionView::DependencyTracker)
      return unless RactorRailsShim.respond_to?(:_reassign_shareable_const, true)
      dt = ::ActionView::DependencyTracker
      raw = dt.instance_variable_defined?(:@trackers) ? dt.instance_variable_get(:@trackers) : nil
      return unless raw
      RactorRailsShim.__send__(:_reassign_shareable_const, :ACTION_VIEW_DEPENDENCY_TRACKERS,
        Ractor.make_shareable(raw.each_pair.to_h.freeze))
      dt.singleton_class.module_eval <<-RUBY, __FILE__, __LINE__ + 1
        def find_dependencies(name, template, view_paths = nil)
          tracker = RactorRailsShim::ACTION_VIEW_DEPENDENCY_TRACKERS[template.handler]
          return [] unless tracker
          tracker.call(name, template, view_paths)
        end

        def register_tracker(extension, tracker)
          handler = ::ActionView::Template.handler_for_extension(extension)
          value = if tracker.respond_to?(:supports_view_paths?)
            tracker
          else
            lambda { |name, template, _| tracker.call(name, template) }
          end
          @trackers[handler] = value
          RactorRailsShim._resnapshot_dependency_trackers!
        end

        def remove_tracker(handler)
          @trackers.delete(handler)
          RactorRailsShim._resnapshot_dependency_trackers!
        end
      RUBY
    end
  end
end
