require "rails/railtie"
require_relative "registry"

module Railtree
  class Railtie < Rails::Railtie
    config.railtree = ActiveSupport::OrderedOptions.new
    config.railtree.urls = true
    config.railtree.mailer_urls = true
    config.railtree.session_cookie = true
    config.railtree.after_setup = nil
    config.railtree.before_database_drop = nil
    config.railtree.prepare_primary_clone = nil
    config.railtree.seeded_template_safe_to_copy = false

    initializer "railtree.cache", before: :initialize_cache, group: :all do |app|
      scope = Railtree.resource_namespace
      next unless scope && Railtree.config.isolation.cache?
      store, *args = Array(app.config.cache_store)
      next unless store == :redis_cache_store
      options = args.last.is_a?(Hash) ? args.pop.dup : {}
      previous = options[:namespace]
      options[:namespace] = if previous.respond_to?(:call)
        -> { [ scope, previous.call ].compact.join(":") }
      else
        [ scope, previous ].compact.join(":")
      end
      app.config.cache_store = [ store, *args, options ]
    end

    initializer "railtree.jobs", after: "active_job.set_configs" do |app|
      next unless app.config.respond_to?(:active_job)
      scope = Railtree.resource_namespace
      next unless scope && Railtree.config.isolation.active_job?
      jobs = app.config.active_job
      # Rails copies the options when Active Job loads. Scope early job classes
      # immediately; railtree.jobs.finalize reconciles initializer overrides
      # before to_prepare callbacks and eager loading cache literal queue names.
      prefix = -> { [ scope, jobs.queue_name_prefix.presence ].compact.join(jobs.queue_name_delimiter || "_") }
      state = { loaded_base: nil, final_prefix: nil, prefix: }
      Railtree::Railtie.job_scoping[app] = state
      ActiveSupport.on_load(:active_job) do
        state[:loaded_base] = self
        self.queue_name_prefix = state[:final_prefix] || prefix.call
      end
    end

    initializer "railtree.cable", after: "action_cable.set_configs" do |app|
      next unless app.config.respond_to?(:action_cable)
      scope = Railtree.resource_namespace
      next unless scope && Railtree.config.isolation.action_cable?
      ActiveSupport.on_load(:action_cable) do
        if cable && cable[:adapter].to_s == "redis"
          self.cable = cable.merge(channel_prefix: [ scope, cable[:channel_prefix] ].compact.join(":"))
        end
      end
    end

    def self.job_scoping
      @job_scoping ||= {}.compare_by_identity
    end

    def self.verify_checkout!
      return unless defined?(ActiveRecord::Railtie)
      return unless Railtree.current
      unless Config.configured?(Rails.root)
        if File.exist?(StateStore.configuration_marker(Railtree.current))
          raise Error, "Restore #{Config::FILE} before booting this previously configured checkout"
        end
        return
      end
      return unless Railtree.config.database.enabled?

      registry = Registry.new(Railtree.current, Railtree.config)
      begin
        registry.claim!(inspect_only: DatabaseUrls.current || Env.inspecting?)
      rescue Registry::Replacement
        raise unless Rails.env.development? && Railtree.config.database.prune? &&
          Env.consume_reclaim?(Railtree.identity) && registry.registered_server?
      end
    end

    def self.install_database_guard!(app)
      require_relative "database_isolation"
      unless app.config.is_a?(DatabaseIsolation::ConfigurationExtension)
        app.config.extend(DatabaseIsolation::ConfigurationExtension)
      end
    end

    def self.provision!
      DatabaseUrls.require_isolation!
      unless Rails.env.development? && Railtree.current && Railtree.config.setup.provision?
        raise Error, "Provisioning requires a linked development checkout with setup.provision enabled"
      end
      callback = Rails.application.config.railtree.after_setup
      raise Error, "Configure config.railtree.after_setup or disable setup.provision" unless callback
      target = Target.new(Railtree.config.name, Railtree.identity, "development")
      raise Error, "after_setup failed" if callback.call(target) == false
    end

    def self.cli_provision!
      provision!
    rescue Error => error
      abort error.message
    end

    config.before_initialize do |app|
      Railtree::Railtie.verify_checkout!
      options = app.config.railtree

      next unless Rails.env.development? && Config.configured?(Rails.root)
      next unless options.urls
      next unless Railtree.current || Railtree.config.server.portless? || ENV.key?("PORT")

      url_options = Railtree.url_options
      if options.mailer_urls && app.config.respond_to?(:action_mailer)
        mailer = app.config.action_mailer
        mailer.default_url_options = (mailer.default_url_options || {}).merge(url_options)
      end
      app.routes.default_url_options.merge!(url_options)
      if Railtree.current && app.config.respond_to?(:action_cable) && url_options[:host] != "localhost"
        app.config.action_cable.allowed_request_origins ||= [ Railtree.app_url.to_s.delete_suffix("/") ]
      end
      app.config.hosts << url_options.fetch(:host) unless app.config.hosts.empty?
    end

    config.before_configuration do |application|
      if DatabaseUrls.current && !ISOLATED_ENVIRONMENTS.include?(Rails.env)
        raise Error, "Database URL overrides require development or test"
      end
      next unless ISOLATED_ENVIRONMENTS.include?(Rails.env) && defined?(ActiveRecord::Railtie)
      next unless ENV.keys.any? { |key| key.end_with?("DATABASE_URL") }
      next unless Config.configured?(application.config.root) && Railtree.current && Railtree.config.database.enabled?

      DatabaseUrls.activate_native!(Railtree.config.database.url_overrides)

      # Base first resolves an empty configuration, before Rails supplies
      # the application's roles. Only the primary URL applies at that point.
      require_relative "database_isolation"
      DatabaseIsolation.resolve({})
      Railtree::Railtie.install_database_guard!(application)
    end

    # A Railtie depending on a Rails finisher pulls the main autoloader ahead
    # of config/initializers. Register these on the application, after its engines.
    config.before_configuration do |application|
      application.initializer "railtree.jobs.finalize", after: :setup_main_autoloader, before: :run_prepare_callbacks do |app|
        state = Railtree::Railtie.job_scoping.delete(app)
        next unless state

        jobs = app.config.active_job
        final_prefix = jobs.queue_name_prefix = state[:prefix].call
        state[:final_prefix] = final_prefix
        if (base = state[:loaded_base])
          base.queue_name_prefix = final_prefix
          base.queue_name_delimiter = jobs.queue_name_delimiter || "_"
        end
      end

      next unless Rails.env.development?

      application.initializer "railtree.session", after: :setup_default_session_store, before: :build_middleware_stack do |app|
        config = app.config
        next unless config.railtree.session_cookie && Railtree.current
        next if config.api_only || !config.session_store || !Config.configured?(Rails.root)

        key = config.session_options[:key] || "_#{Railtree.config.name}_session"
        config.session_options[:key] = Railtree.suffixed(key)
      end
    end

    initializer "railtree.database_guard", before: "active_record.initialize_database" do |app|
      if Railtree.current && defined?(ActiveRecord::Railtie) && Config.configured?(Rails.root) && Railtree.config.database.enabled?
        Railtree::Railtie.install_database_guard!(app)
      elsif DatabaseUrls.current
        raise Error, "Database URL overrides require a linked checkout with Active Record isolation"
      end
    end

    rake_tasks do
      DatabaseUrls.require_isolation!
      Railtree::Railtie.verify_checkout!

      linked_task = lambda do |name, error_message, &block|
        task name => "db:load_config" do
          unless Rails.env.development? && Railtree.current && Env.setup_for?(Railtree.identity)
            abort error_message
          end
          block.call
        rescue Railtree::Error => error
          abort error.message
        end
      end

      namespace :railtree do
        linked_task.call(:setup, "Worktree setup requires a linked development checkout") do
          require_relative "postgresql/workflow"
          PostgreSQL::Workflow.setup!(reset: Env.reset?)
        end

        linked_task.call(:pre_setup, "Worktree setup requires a linked development checkout") do
          require_relative "postgresql/workflow"
          PostgreSQL::Workflow.pre_setup!(reset: Env.reset?)
        end

        namespace :template do
          %w[status refresh remove].each do |action|
            linked_task.call(action, "Template commands require a linked development checkout") do
              require_relative "seeded_template"
              SeededTemplate.new.public_send(action)
            end
          end
        end
      end

      if ENV[Env::SETUP]
        task = (Rake.application.top_level_tasks & %w[db:prepare db:reset]).first
        if task
          Rake::Task.define_task("db:load_config") do
            if Railtree.current && Env.setup_for?(Railtree.identity) && (Railtree.config.database.prune? || Railtree.config.database.copy?)
              require_relative "postgresql/workflow"
              PostgreSQL::Workflow.track_setup(Rake::Task[task])
            end
          end
        end
      end
    end

    generators do
      require_relative "../generators/railtree/install_generator"
    end
  end
end
