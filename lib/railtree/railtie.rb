require "rails/railtie"

module Railtree
  class Railtie < Rails::Railtie
    config.railtree = ActiveSupport::OrderedOptions.new
    config.railtree.urls = true
    config.railtree.mailer = true
    config.railtree.session_store = true

    config.before_initialize do |app|
      options = app.config.railtree

      next unless Rails.env.development? && Rails.root.join(Config::FILE).file?
      next unless options.urls
      next unless Railtree.current || Railtree.config.portless? || ENV.key?("PORT")

      url_options = Railtree.url_options
      if options.mailer && app.config.respond_to?(:action_mailer)
        mailer = app.config.action_mailer
        mailer.default_url_options = (mailer.default_url_options || {}).merge(url_options)
      end
      app.routes.default_url_options.merge!(url_options)
      app.config.hosts << url_options.fetch(:host) unless app.config.hosts.empty?
    end

    config.before_configuration do |application|
      if DatabaseUrls.current && !ISOLATED_ENVIRONMENTS.include?(Rails.env)
        raise Error, "Database URL overrides require development or test"
      end
      next unless ISOLATED_ENVIRONMENTS.include?(Rails.env) && defined?(ActiveRecord::Railtie)
      next unless ENV.keys.any? { |key| key.end_with?("DATABASE_URL") }
      next unless application.config.root.join(Config::FILE).file? && Railtree.current && Railtree.config.database?

      # Base first resolves an empty configuration, before Rails supplies
      # the application's roles. Only the primary URL applies at that point.
      require_relative "database_configuration"
      DatabaseConfiguration.resolve({})
      application.config.extend(DatabaseTaskConfiguration)
    end

    # A Railtie depending on a Rails finisher pulls the main autoloader ahead
    # of config/initializers. Register this on the application, after its engines.
    config.before_configuration do |application|
      next unless Rails.env.development?

      application.initializer "railtree.session", after: :setup_default_session_store, before: :build_middleware_stack do |app|
        config = app.config
        next unless config.railtree.session_store && Railtree.current
        next if config.api_only || !config.session_store || !Rails.root.join(Config::FILE).file?

        key = config.session_options[:key] || "_#{Railtree.config.name}_session"
        config.session_options[:key] = Railtree.suffixed(key)
      end
    end

    initializer "railtree.database_guard", before: "active_record.initialize_database" do |app|
      if Railtree.current && defined?(ActiveRecord::Railtie) && Rails.root.join(Config::FILE).file? && Railtree.config.database?
        require_relative "database_configuration"
        app.config.extend(DatabaseConfiguration)
      elsif DatabaseUrls.current
        raise Error, "Database URL overrides require a linked checkout with Active Record isolation"
      end
    end

    # Use the Rails processes already started by bin/setup and test preparation.
    rake_tasks do
      DatabaseUrls.require_isolation!
      next unless ENV["RAILTREE_SETUP"]

      require_relative "setup"
      (Setup::TEMPLATE_ACTIONS + %w[prepare reset]).each do |action|
        task "railtree:#{action}" => "db:load_config" do
          unless Rails.env.development? && Railtree.current && ENV["RAILTREE_SETUP"] == Railtree.identity
            abort "Database copying requires a linked development checkout"
          end
          if action == "reset"
            require_relative "databases"
            Databases.reset!
          elsif action == "prepare" && Railtree.config.database_strategy == "clone"
            require_relative "database_cloner"
            DatabaseCloner.new.run
          else
            require_relative "seeded_template"
            SeededTemplate.new.run(action == "prepare" ? nil : action.delete_prefix("template:"))
          end
        rescue Railtree::Error => error
          abort error.message
        end
      end

      task = (Rake.application.top_level_tasks & %w[db:prepare db:reset]).first
      next unless task

      Rake::Task.define_task("db:load_config") do
        if Railtree.current && ENV["RAILTREE_SETUP"] == Railtree.identity && (Railtree.config.prune? || Railtree.config.copy?)
          require_relative "databases"
          Databases.track_setup(Rake::Task[task])
        end
      end
    end

    generators do
      require_relative "../generators/railtree/install_generator"
    end
  end
end
