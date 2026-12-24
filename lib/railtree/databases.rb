require_relative "setup"
require_relative "registry"
require_relative "postgresql_connection"

module Railtree
  # Setup records ownership in the existing database tasks. Cleanup uses a
  # dedicated development Rails process so it can switch the primary pool.
  class Databases
    include PostgreSQLConnection

    def self.external?(db)
      Railtree.config.external_databases.include?(db.name) && !db.database_tasks? && !db.replica?
    end

    def self.development_roles
      ActiveRecord::Base.configurations.configs_for(env_name: "development")
        .reject { |db| external?(db) }
        .map(&:name) - ["primary"]
    end

    def self.track_setup(task)
      roles = Railtree.config.copy? ? development_roles : Railtree.config.databases
      new(Railtree.identity, roles:).track_setup(task)
    end

    def self.reset!
      DatabaseUrls.require_isolation!
      raise Error, "Reset requires a linked development checkout" unless Rails.env.development? && Railtree.current
      configs = ActiveRecord::Base.configurations
      roles = development_roles
      unless configs.configs_for(env_name: "test").reject { |db| external?(db) }.map(&:name) == ["primary"]
        raise Error, "Copy strategy resets require a single test primary"
      end
      # Check every selected source before any cleanup, even when the
      # destination exists and ordinary setup would simply keep it.
      case Railtree.config.database_strategy
      when "seeded"
        require_relative "seeded_template"
        SeededTemplate.new.run("validate")
      when "clone"
        require_relative "database_cloner"
        DatabaseCloner.new.run(validate_only: true)
      end
      run("prepare") if Railtree.config.prune?
      FileUtils.rm_f(Setup.marker_path(Railtree.current, Railtree.config))
      Registry.new(Railtree.current, Railtree.config).reset do |entry, verify|
        databases = new(Railtree.identity, roles:, server: entry["server"])
        databases.drop!(cloned_primary: Registry.primary_clone?(entry), reset: true, &verify)
      end
    end

    def self.run(action)
      raise Error, "Worktree cleanup requires development" unless Rails.env.development?
      registry = Registry.new(GitWorktree.new(Rails.root), Railtree.config)
      registry.run(action) do |entry, verify|
        identity = entry.fetch("identity")
        unless entry["server"]
          raise Error, "No recorded PostgreSQL server for #{identity}. Cannot verify whether its databases are already absent. " \
            "Run bin/worktree --skip-server with prune enabled in the original checkout, or review the orphan manually if it is gone."
        end
        databases = new(identity, roles: entry.fetch("databases"), server: entry.fetch("server"))
        databases.drop!(cloned_primary: Registry.primary_clone?(entry), &verify)
      end
    rescue Error => error
      abort error.message
    end

    def initialize(identity, config = Railtree.config, roles: config.databases, server: nil)
      DatabaseUrls.require_isolation!
      raise Error, "Invalid worktree identity" unless /\A[a-z0-9_]{1,12}_[0-9a-f]{8}\z/.match?(identity)

      @server = server
      @primary = config.database("development", identity:)
      @development = [ @primary ] + roles.map { |role| config.database("development", role, identity:) }
      @test = config.database("test", identity:)
      unless (@development + [ @test ]).all? { |name| name.match?(/\A[a-z0-9_]+\z/) && name.bytesize <= 63 }
        raise Error, "Invalid or overlong PostgreSQL database name"
      end
      @workers = /\A#{Regexp.escape(@test)}_[0-9]+\z/
    end

    def environment_for(name)
      return "development" if @development.include?(name)
      "test" if name == @test || name.match?(@workers)
    end

    def register_setup
      original = ActiveRecord::Base.connection_db_config
      return unless original.adapter == "postgresql"

      @config = original.configuration_hash
      verify_configuration!
      begin
        connect("postgres") do
          registry = Registry.new(Railtree.current, Railtree.config)
          roles = ActiveRecord::Base.configurations.configs_for(env_name: "development")
            .reject { |db| self.class.external?(db) }
            .map(&:name)
          registry.record_setup(@server, Railtree.config.databases & roles, setup_id: ENV["RAILTREE_SETUP_ID"])
        end
      ensure
        ActiveRecord::Base.establish_connection(original)
      end

      @server
    end

    def track_setup(task)
      original = ActiveRecord::Base.connection_db_config
      if Railtree.config.prune?
        return unless register_setup
      else
        # Copy setup can include writers outside the supported reset layout.
        # Never initialize metadata for those or enroll this checkout in pruning.
        @config = original.configuration_hash
        begin
          verify_configuration!
        rescue Error
          return
        end
      end

      # A fresh app may have neither migrations nor a schema dump. Only a
      # successful CREATE issued by this task authorizes initializing metadata.
      created = []
      listener = ActiveSupport::Notifications.subscribe("sql.active_record") do |event|
        next if event.payload[:exception]
        name = event.payload[:sql][/\ACREATE DATABASE "([a-z0-9_]+)"/, 1]
        created << name if name && (@development.include?(name) || name == @test)
      end
      task.enhance do
        ActiveSupport::Notifications.unsubscribe(listener)
        begin
          created.uniq.each { |name| initialize_metadata(name) }
        ensure
          ActiveRecord::Base.establish_connection(original)
        end
      end
    end

    def drop!(cloned_primary: false, reset: false)
      raise Error, "Worktree cleanup requires development" unless Rails.env.development?
      original = ActiveRecord::Base.connection_db_config
      @config = original.configuration_hash
      verify_configuration!
      raise Error, "No recorded PostgreSQL server" unless @server || reset

      begin
        remaining = inventory
        yield
        if remaining.empty?
          puts "Worktree databases for #{@primary} are already absent on the verified PostgreSQL server."
          return
        end
        remaining.each { |name, oid| verify_environment!(name, oid) }
        callback = Rails.application.config.railtree.before_database_drop
        if callback && remaining.key?(@primary)
          yield
          oid = remaining.fetch(@primary)
          verify_environment!(@primary, oid) do |metadata, connection|
            # The cleanup branch may see a different schema's metadata table.
            if cloned_primary || metadata[:railtree_cloned_from]
              unless prepared_primary?(metadata, connection, oid)
                raise Error, "Cannot run before_database_drop on cloned primary #{@primary}. Cannot verify clone preparation."
              end
            end
            invoke_callback(callback)
          end
        elsif callback
          warn "Skipping before_database_drop: #{@primary} is already absent"
        end

        # Drop the primary first. If interrupted after that, a retry can finish
        # the remaining databases without invoking the application again.
        remaining.keys.sort_by { |name| name == @primary ? 0 : 1 }.each do |name|
          verify_environment!(name, remaining.fetch(name))
          connect("postgres") do |connection|
            yield
            raise Error, "Database inventory changed for #{@primary}" unless remaining == targets(connection)
            connection.drop_database(name)
            puts "Dropped #{name}"
          end
          remaining.delete(name)
        end
        raise Error, "Databases reappeared for #{@primary}" unless inventory.empty?
      ensure
        ActiveRecord::Base.establish_connection(original)
      end
    end

    private
      # Check the authorization recorded on this copy, even if the checkout
      # has since switched strategies or the template has been removed.
      def prepared_primary?(metadata, connection, oid)
        source = metadata[:railtree_cloned_from]
        return false unless source

        options = Rails.application.config.railtree
        stamp = preparation_stamp(connection, @primary, oid)
        recorded = metadata[:railtree_prepared_primary]
        (options.prepare_primary_clone && recorded == stamp) ||
          (options.seeded_template_safe_to_copy == true && recorded == "seeded:#{source}:#{stamp}")
      end

      def invoke_callback(callback)
        reset_models
        callback.call
      ensure
        reset_models
      end

      # Model classes retain attribute types even after their pool is replaced.
      def reset_models
        ActiveRecord::Base.descendants.each do |model|
          next if model.abstract_class? || model.connection_specification_name != ActiveRecord::Base.connection_specification_name
          model.reset_column_information
        end
      end

      def initialize_metadata(name)
        connect(name) do |connection|
          metadata = connection.pool.internal_metadata
          next if metadata.table_exists? || connection.data_sources.any?
          metadata.create_table_and_set_flags(environment_for(name))
        end
      end

      def verify_configuration!
        configs = ActiveRecord::Base.configurations.configs_for(include_hidden: true)
        local, others = configs.partition { |db| ISOLATED_ENVIRONMENTS.include?(db.env_name) }
        # Cleanup never targets an external database, wherever it lives. One that
        # shares a worktree database still has to be disconnected before the drop.
        local.reject! { |db| self.class.external?(db) }
        unless @config[:adapter] == "postgresql" && local.all? { |db| db.adapter == "postgresql" }
          raise Error, "Worktree cleanup supports PostgreSQL only"
        end
        if others.any? { |db| environment_for(db.database.to_s) }
          raise Error, "Database is also configured outside development and test"
        end

        endpoints = local.map do |db|
          unless db.database == Railtree.database(db.env_name, db.name)
            raise Error, "Unexpected #{db.env_name} database for #{db.name}"
          end
          local_endpoint(db.configuration_hash)
        end
        primary = local.find { |db| db.env_name == Rails.env && db.name == "primary" }
        unless endpoints.uniq.one? && @config == primary&.configuration_hash
          raise Error, "Worktree databases must share a local PostgreSQL server"
        end
      end

      def inventory
        connect("postgres") { |connection| targets(connection) }
      end

      def targets(connection)
        names = (@development + [ @test ]).map { |name| connection.quote(name) }
        rows = connection.select_rows(<<~SQL)
          SELECT datname, oid, pg_get_userbyid(datdba) = current_user, #{active_sessions_sql}
            FROM pg_catalog.pg_database d
           WHERE datname IN (#{names.join(", ")}) OR datname ~ #{connection.quote("^#{@test}_[0-9]+$")}
        SQL
        rows.to_h do |name, oid, owned, sessions|
          raise Error, "Unexpected database #{name}" unless environment_for(name)
          raise Error, "Another user owns #{name}" unless owned
          raise Error, "Active connections to #{name}" unless sessions.zero?
          [ name, oid ]
        end
      end
  end
end
