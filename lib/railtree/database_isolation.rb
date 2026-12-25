require "active_record/database_configurations"

module Railtree
  class DatabaseIsolation
    # Rails appends the worker number after it has resolved database.yml.
    WORKER_SUFFIX_BYTES = "_999999".bytesize

    # Extend only this application's configuration in a linked checkout. Rails
    # reads it for both normal boot and database tasks. Leave the YAML untouched.
    module ConfigurationExtension
      def load_database_yaml
        super.tap { |raw| DatabaseIsolation.resolve(raw) }
      end

      def database_configuration
        DatabaseIsolation.new(Railtree.config, Railtree.current).apply(super, Rails.env)
      end
    end

    # Let Rails select the applicable URLs. Parser errors can include credentials.
    def self.resolve(raw)
      ActiveRecord::DatabaseConfigurations.new(raw)
    rescue URI::Error
      raise Error, "Invalid database URL. Check the connection settings.", cause: nil
    end

    # SQLite paths are relative to the app but can live anywhere in its checkout.
    def self.local_sqlite_path?(name, tree)
      return true if name == ":memory:"
      return false unless name.is_a?(String) && !name.empty? && !name.start_with?("file:")
      path = File.expand_path(name, tree.app_root)
      return false unless path.start_with?("#{tree.root}/")
      parent = path
      parent = File.dirname(parent) until File.exist?(parent) || File.symlink?(parent)
      real = File.realpath(parent)
      real == tree.root || real.start_with?("#{tree.root}/")
    rescue SystemCallError, ArgumentError
      false
    end

    def initialize(config, tree)
      @config = config
      @tree = tree
    end

    def apply(raw, env = nil)
      settings = raw.deep_dup
      expected = {}
      targets = {}
      managed_sources = @config.database.managed_source_roles
      ISOLATED_ENVIRONMENTS.each do |environment|
        next unless settings.key?(environment)
        section = settings[environment]
        roles = section.is_a?(Hash) && section.values.all?(Hash) ? section : { "primary" => section }
        roles.each do |role, db|
          unless db.is_a?(Hash) && db["database"].is_a?(String) && !db["database"].empty?
            raise Error, "Set an explicit database in database.yml for #{environment}.#{role}. Use connection URLs without database names."
          end
          source = db.fetch("database")
          target = isolated_name(db, environment, role)
          # Custom names can produce the same isolated name as a conventional
          # one. Check the original before replacing it, allowing Railtree.database.
          if environment == "development" && managed_sources.include?(role) && Env.setup_for?(@tree.identity)
            conventional = @config.database_name(environment, role)
            unless source == conventional || source == @config.database_name(environment, role, identity: @tree.identity)
              raise Error, "Cloning development.#{role} requires the conventional source #{conventional}. Check name in #{Config::FILE}."
            end
          end
          # Writers and replicas may intentionally name the same source.
          adapter = db["adapter"] == "trilogy" ? "mysql2" : db["adapter"]
          original, owner = targets[[ adapter, target ]] ||= [ source, "#{environment}.#{role}" ]
          if original != source
            raise Error, "#{owner} and #{environment}.#{role} map different databases to the same worktree name. Rename one in database.yml."
          end
          db["database"] = target
          expected[[ environment, role ]] = db
        end
      end

      # Rails merges DATABASE_URL and named URLs after reading database.yml.
      # Check the same resolved values, including replicas and hidden roles.
      DatabaseUrls.current&.apply!(expected, env || Rails.env)
      resolved = self.class.resolve(settings)
      resolved.configs_for(include_hidden: true).each do |db|
        next unless ISOLATED_ENVIRONMENTS.include?(db.env_name)
        target = expected[[ db.env_name, db.name ]]
        unless target && target["database"] == db.database && target["adapter"] == db.adapter
          raise Error, "Worktree database must be #{target&.fetch("database") || "explicitly configured"} for #{db.env_name}.#{db.name}. Check connection URLs."
        end
        if target["replica"] && !db.replica?
          raise Error, "Connection URL disables replica protection for #{db.env_name}.#{db.name}."
        end
        if target["database_tasks"] == false && (db.database_tasks? || db.configuration_hash[:database_tasks] != false)
          raise Error, "Connection URL enables database tasks for unmanaged #{db.env_name}.#{db.name}."
        end
      end
      settings
    end

    private
      def isolated_name(db, env, role)
        name = db.fetch("database")
        if @config.database.prune? && db["adapter"] != "postgresql"
          raise Error, "Worktree cleanup supports PostgreSQL only. Disable database.prune in #{Config::FILE}."
        end
        if db["database_tasks"] == false && !db["replica"]
          return name if @config.database.external.include?(role)
          raise Error, "Confirm unmanaged #{env}.#{role} in database.external before sharing it across worktrees."
        end

        case db["adapter"]
        when "sqlite3"
          unless self.class.local_sqlite_path?(name, @tree)
            raise Error, "SQLite databases must be inside this worktree. Use a checkout-local path in database.yml."
          end
          name
        when "postgresql", "mysql2", "trilogy"
          identity = @tree.identity
          standard = @config.database_name(env, identity:)
          # A replica typically names its writer's database. Give both the same
          # target even though the replica has a different configuration name.
          prefix = @config.database_name(env)
          isolated = if name == standard || name.start_with?("#{standard}_")
            name
          elsif name == prefix || name.start_with?("#{prefix}_")
            name.sub(prefix, standard)
          elsif name.end_with?("_#{env}")
            # Insert the worktree identity before the trailing _development/_test suffix
            # instead of duplicating it.
            "#{name.delete_suffix("_#{env}")}_#{identity}_#{env}"
          else
            "#{name}_#{identity}_#{env}"
          end
          limit = db["adapter"] == "postgresql" ? 63 : 64
          limit -= WORKER_SUFFIX_BYTES if env == "test"
          if isolated.bytesize > limit
            raise Error, "Worktree database name for #{env}.#{role} exceeds #{limit} bytes. Shorten the base name."
          end
          isolated
        else
          raise Error, "Unsupported adapter for #{env}.#{role}. Set database: false in #{Config::FILE} to manage isolation yourself."
        end
      end
  end
end
