require "rails/railtie"
require_relative "registry"

module Railtree
  class Railtie < Rails::Railtie
    config.railtree = ActiveSupport::OrderedOptions.new
    config.railtree.urls = true
    config.railtree.mailer_urls = true
    config.railtree.session_cookie = true

    initializer "railtree.cache", before: :initialize_cache, group: :all do |app|
      scope = Railtree.resource_namespace
      next unless scope && Railtree.config.isolation["cache"]
      store, *args = Array(app.config.cache_store)
      next unless store == :redis_cache_store
      options = args.last.is_a?(Hash) ? args.pop.dup : {}
      previous = options[:namespace]
      options[:namespace] = if previous.respond_to?(:call)
        -> { [scope, previous.call].compact.join(":") }
      else
        [scope, previous].compact.join(":")
      end
      app.config.cache_store = [store, *args, options]
    end

    initializer "railtree.jobs", after: "active_job.set_configs" do |app|
      next unless app.config.respond_to?(:active_job)
      scope = Railtree.resource_namespace
      next unless scope && Railtree.config.isolation["active_job"]
      jobs = app.config.active_job
      # Rails copies the options when Active Job loads. Scope early job classes
      # immediately, then pick up any later changes from config/initializers.
      prefix = -> { [scope, jobs.queue_name_prefix.presence].compact.join(jobs.queue_name_delimiter || "_") }
      loaded_base = final_prefix = nil
      ActiveSupport.on_load(:active_job) do
        loaded_base = self
        self.queue_name_prefix = final_prefix || prefix.call
      end
      app.config.after_initialize do
        final_prefix = jobs.queue_name_prefix = prefix.call
        if loaded_base
          loaded_base.queue_name_prefix = final_prefix
          loaded_base.queue_name_delimiter = jobs.queue_name_delimiter || "_"
        end
      end
    end

    initializer "railtree.cable", after: "action_cable.set_configs" do |app|
      next unless app.config.respond_to?(:action_cable)
      scope = Railtree.resource_namespace
      next unless scope && Railtree.config.isolation["action_cable"]
      ActiveSupport.on_load(:action_cable) do
        if cable && cable[:adapter].to_s == "redis"
          self.cable = cable.merge(channel_prefix: [scope, cable[:channel_prefix]].compact.join(":"))
        end
      end
    end

    def self.verify_checkout!
      return unless defined?(ActiveRecord::Railtie)
      return unless Railtree.current
      unless Config.configured?(Rails.root)
        if File.exist?(Registry.configuration_marker(Railtree.current))
          raise Error, "Restore #{Config::FILE} before booting this previously configured checkout"
        end
        return
      end
      return unless Railtree.config.database?

      registry = Registry.new(Railtree.current, Railtree.config)
      begin
        registry.claim!(inspect_only: DatabaseUrls.current || ENV["RAILTREE_INSPECT"] == "1")
      rescue Registry::Replacement
        raise unless Rails.env.development? && Railtree.config.prune? &&
          ENV.delete("RAILTREE_RECLAIM") == Railtree.identity && registry.registered_server?
      end
    end

    config.before_initialize do |app|
      Railtree::Railtie.verify_checkout!
      options = app.config.railtree

      next unless Rails.env.development? && Config.configured?(Rails.root)
      next unless options.urls
      next unless Railtree.current || Railtree.config.portless? || ENV.key?("PORT")

      url_options = Railtree.url_options
      if options.mailer_urls && app.config.respond_to?(:action_mailer)
        mailer = app.config.action_mailer
        mailer.default_url_options = (mailer.default_url_options || {}).merge(url_options)
      end
      app.routes.default_url_options.merge!(url_options)
      if Railtree.current && app.config.respond_to?(:action_cable) && url_options[:host] != "localhost"
        app.config.action_cable.allowed_request_origins ||= [Railtree.app_url.to_s.delete_suffix("/")]
      end
      app.config.hosts << url_options.fetch(:host) unless app.config.hosts.empty?
    end

    config.before_configuration do |application|
      if DatabaseUrls.current && !ISOLATED_ENVIRONMENTS.include?(Rails.env)
        raise Error, "Database URL overrides require development or test"
      end
      next unless ISOLATED_ENVIRONMENTS.include?(Rails.env) && defined?(ActiveRecord::Railtie)
      next unless ENV.keys.any? { |key| key.end_with?("DATABASE_URL") }

      next unless Config.configured?(application.config.root) && Railtree.current && Railtree.config.database?

      DatabaseUrls.activate_native!(Railtree.config.url_overrides)

      # Base first resolves an empty configuration, before Rails supplies
      # the application's roles. Only the primary URL applies at that point.
      require_relative "database_configuration"
      DatabaseConfiguration.resolve({})
      application.config.extend(DatabaseConfiguration)
    end

    # A Railtie depending on a Rails finisher pulls the main autoloader ahead
    # of config/initializers. Register this on the application, after its engines.
    config.before_configuration do |application|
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
      if Railtree.current && defined?(ActiveRecord::Railtie) && Config.configured?(Rails.root) && Railtree.config.database?
        require_relative "database_configuration"
        app.config.extend(DatabaseConfiguration)
      elsif DatabaseUrls.current
        raise Error, "Database URL overrides require a linked checkout with Active Record isolation"
      end
    end

    rake_tasks do
      DatabaseUrls.require_isolation!
      Railtree::Railtie.verify_checkout!

      namespace :railtree do
        task setup: "db:load_config" do
          unless Rails.env.development? && Railtree.current && ENV["RAILTREE_SETUP"] == Railtree.identity
            abort "Worktree setup requires a linked development checkout"
          end
          require_relative "databases"
          Databases.setup!(reset: ENV["RAILTREE_RESET"] == "1")
        rescue Railtree::Error => error
          abort error.message
        end

        task pre_setup: "db:load_config" do
          unless Rails.env.development? && Railtree.current && ENV["RAILTREE_SETUP"] == Railtree.identity
            abort "Worktree setup requires a linked development checkout"
          end
          require_relative "databases"
          Databases.pre_setup!(reset: ENV["RAILTREE_RESET"] == "1")
        rescue Railtree::Error => error
          abort error.message
        end

        namespace :template do
          %w[status refresh remove].each do |action|
            task action => "db:load_config" do
              unless Rails.env.development? && Railtree.current && ENV["RAILTREE_SETUP"] == Railtree.identity
                abort "Template commands require a linked development checkout"
              end
              require_relative "seeded_template"
              SeededTemplate.new.run(action)
            rescue Railtree::Error => error
              abort error.message
            end
          end
        end
      end

      if ENV["RAILTREE_SETUP"]
        task = (Rake.application.top_level_tasks & %w[db:prepare db:reset]).first
        if task
          Rake::Task.define_task("db:load_config") do
            if Railtree.current && ENV["RAILTREE_SETUP"] == Railtree.identity && (Railtree.config.prune? || Railtree.config.copy?)
              require_relative "databases"
              Databases.track_setup(Rake::Task[task])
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
