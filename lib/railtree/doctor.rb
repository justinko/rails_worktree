require "json"
require "open3"
require_relative "registry"
require_relative "server"
require_relative "storage_config"

module Railtree
  # Only forward fixed diagnostic messages. An application can log arbitrary
  # connection details (including on failed boot) on either output stream.
  class Doctor
    def initialize(root, environment = ENV)
      @root = root
      @environment = environment
      @checks = []
    end

    def run
      env = Env.rails_env(@environment)
      unless ISOLATED_ENVIRONMENTS.include?(env)
        return error("environment", "Run doctor in development or test")
      end
      tree = GitWorktree.new(@root)
      config = Config.load(@root)
      if tree.linked?
        if config.database.enabled?
          owned = Registry.new(tree, config).claim!(inspect_only: true)
          owned ? pass("checkout", "Checkout instance matches") : warn("checkout", "No recorded owner yet. Run setup")
        end
      else
        warn("checkout", "Main checkout uses the original databases")
      end
      check_ports(config, tree) if env == "development"
      inspect_rails(env)
      @checks
    rescue Registry::Replacement
      error("checkout", "Previous checkout owns the databases. Review ownership before setup")
    rescue Error, SystemCallError, Psych::Exception, ArgumentError
      error("configuration", "Cannot verify Git checkout, ownership or config/railtree.yml")
    end

    def self.runtime
      doctor = new(Rails.root)
      doctor.rails_checks
    end

    def rails_checks
      @scope = Railtree.resource_namespace
      check_databases
      check_browser if Rails.env.development? && Railtree.current
      check_cache
      check_jobs if defined?(ActiveJob::Railtie)
      check_cable if defined?(ActionCable::Engine)
      check_storage if defined?(ActiveStorage::Engine)
      @checks
    end

    private
      def check_ports(config, tree)
        Server.ports_for(config, tree, environment: @environment).each do |key, port|
          Server.check_port(port, key)
          pass("port", "#{key} #{port} available at check time")
        rescue Error
          warn("port", "#{key} #{port} unavailable or already running")
        end
      rescue Error
        error("port", "Invalid or duplicate service ports. Check PORT and service overrides")
      end

      def inspect_rails(env)
        command = 'require "railtree/doctor"; puts "RAILTREE_CHECKS=" + JSON.generate(Railtree::Doctor.runtime)'
        # This internal runner must never opt into a developer's scratch database.
        variables = {
          "RAILS_ENV" => env,
          Env::INSPECT => "1",
          Env::RECLAIM => nil,
          Env::MANAGEMENT => "1"
        }
        output, _, status = Open3.capture3(variables, "bin/rails", "runner", command, chdir: @root)
        line = output.lines.reverse.find { |s| s.start_with?("RAILTREE_CHECKS=") }
        return error("rails", "Cannot inspect Rails. Check application boot in this environment") unless status.success? && line

        @checks.concat(JSON.parse(line.delete_prefix("RAILTREE_CHECKS=")))
      rescue SystemCallError, JSON::ParserError
        error("rails", "Cannot read diagnostics from bin/rails runner")
      end

      def check_databases
        return unless defined?(ActiveRecord::Railtie)
        return warn("database", "Database isolation disabled") unless Railtree.config.database.enabled?
        return unless Railtree.current

        require_relative "database_isolation"
        configs = ActiveRecord::Base.configurations
        ISOLATED_ENVIRONMENTS.each do |env|
          roles = configs.configs_for(env_name: env, include_hidden: true)
          next warn(env, "No configured database") if roles.empty?

          external, managed = roles.partition { |db| Railtree.config.database.external_role?(db) }
          warn(env, "Unmanaged database may be shared") if external.any?
          if env == Rails.env && !active_primary_matches?(configs.find_db_config(env))
            error(env, "The active primary connection does not match the configured database")
          elsif managed.any? { |db| !isolated_database?(db) }
            error(env, "Cannot verify resolved database targets")
          elsif managed.any?
            pass(env, "Managed database targets scoped to this checkout")
          end
        end
      end

      # Inspect the pool without checking out a connection or printing credentials.
      def active_primary_matches?(expected)
        active = ActiveRecord::Base.connection_db_config
        return false unless expected && active && active.adapter == expected.adapter
        if active.adapter == "sqlite3"
          return true if active.database == expected.database
          return false unless [ active, expected ].all? { |db| DatabaseIsolation.local_sqlite_path?(db.database, Railtree.current) }
          return false if [ active.database, expected.database ].include?(":memory:")
          File.expand_path(active.database, Rails.root) == File.expand_path(expected.database, Rails.root)
        else
          keys = %i[database host port socket schema_search_path]
          active.configuration_hash.values_at(*keys) == expected.configuration_hash.values_at(*keys)
        end
      rescue ActiveRecord::ConnectionNotEstablished
        false
      end

      def isolated_database?(db)
        if db.adapter == "sqlite3"
          DatabaseIsolation.local_sqlite_path?(db.database, Railtree.current)
        else
          db.database.to_s.include?("_#{Railtree.identity}_#{db.env_name}")
        end
      end

      def check_browser
        host = Rails.application.routes.default_url_options[:host].to_s
        if host.include?(Railtree.identity.tr("_", "-")) && host == Railtree.app_url.host
          pass("hostname", "Distinct browser hostname")
        else
          warn("hostname", "Check the browser hostname and custom cookies. Ports alone share cookies")
        end
        config = Rails.application.config
        return if config.api_only || !config.session_store
        if config.session_options[:domain]
          warn("session", "Explicit cookie domain may span checkouts")
        elsif config.session_options[:key].to_s.end_with?("_#{Railtree.identity}")
          pass("session", "Scoped Rails session key")
        else
          warn("session", "Rails session key has no checkout suffix")
        end
      end

      def check_cache
        cache = Rails.cache
        case cache.class.name
        when "ActiveSupport::Cache::MemoryStore", "ActiveSupport::Cache::NullStore"
          pass("cache", "Process-local or disabled cache")
        when "ActiveSupport::Cache::FileStore"
          local_path?(cache.cache_path) ? pass("cache", "Local file cache") : warn("cache", "Check shared file cache path")
        when "ActiveSupport::Cache::RedisCacheStore"
          prefix = cache.options[:namespace]
          if prefix.respond_to?(:call)
            warn("cache", "Dynamic Redis namespace requires verification")
          elsif scoped?(prefix, ":")
            pass("cache", "Scoped Redis cache namespace")
          else
            warn("cache", "Redis cache may be shared. Check isolation.cache")
          end
        else
          warn("cache", "Verify cache adapter storage and connection")
        end
      end

      def check_jobs
        adapter = ActiveJob::Base.queue_adapter.class.name
        if %w[Async Inline Test].any? { |name| adapter == "ActiveJob::QueueAdapters::#{name}Adapter" }
          pass("jobs", "Process-local jobs")
        elsif scoped?(ActiveJob::Base.queue_name_prefix, ActiveJob::Base.queue_name_delimiter)
          warn("jobs", "Queue prefix scoped. Verify worker subscriptions")
        else
          warn("jobs", "Verify job backend isolation and worker subscriptions")
        end
      end

      def check_cable
        settings = ActionCable.server.config.cable || {}
        case Railtree::Railtie.cable_adapter(settings)
        when "async", "test", "inline"
          pass("cable", "Process-local channels")
        when "redis"
          scoped?(settings[:channel_prefix], ":") ? pass("cable", "Scoped Redis channels") :
            warn("cable", "Redis channels may be shared. Check isolation.action_cable")
        else
          warn("cable", "Verify Action Cable adapter storage and connection")
        end
      end

      def scoped?(prefix, separator)
        @scope && (prefix == @scope || prefix.to_s.start_with?("#{@scope}#{separator}"))
      end

      def check_storage
        storage = Rails.application.config.active_storage
        services = StorageConfig.load(allow_missing: true)
        entry = services.with_indifferent_access[storage.service]
        case entry&.dig(:service).to_s.downcase
        when "disk"
          if local_path?(entry[:root])
            pass("storage", "Default disk root is checkout-local")
          else
            warn("storage", "Default disk root may be shared")
          end
        when "mirror"
          warn("storage", "Review mirror destinations. Only local primary uploads are copied")
        else
          warn("storage", "Remote or unknown service. Cloned records may refer to shared objects")
        end
      rescue StandardError
        warn("storage", "Cannot resolve Active Storage configuration")
      end

      def local_path?(path)
        return false if path.to_s.empty?
        root = Rails.root.realpath
        raw = path.to_s
        app_prefix = "#{Rails.root}/"
        expanded = if raw.start_with?(app_prefix)
          File.expand_path(raw.delete_prefix(app_prefix), root)
        else
          File.expand_path(raw, root)
        end
        candidate = Pathname(expanded)
        return false unless candidate.to_s.start_with?("#{root}/")
        candidate.ascend do |part|
          return true if part == root
          return false if part.symlink?
        end
        false
      end

      def pass(check, message) = add("pass", check, message)
      def warn(check, message) = add("warn", check, message)
      def error(check, message) = add("error", check, message)

      def add(status, check, message)
        @checks << { "status" => status, "check" => check, "message" => message }
      end
  end
end
