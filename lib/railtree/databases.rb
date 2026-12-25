require "fileutils"
require_relative "registry"
require_relative "adapters/postgresql"

module Railtree
  # Manages PostgreSQL worktree registration, metadata initialization, resets,
  # and verified cleanup. Uses Adapters::PostgreSQL's isolated admin connections
  # so only user-land callbacks need to switch ActiveRecord::Base.
  class Databases
    def self.external?(db)
      Railtree.config.external_databases.include?(db.name) && !db.database_tasks? && !db.replica?
    end

    def self.development_roles
      ActiveRecord::Base.configurations.configs_for(env_name: "development")
        .reject { |db| external?(db) }
        .map(&:name) - [ "primary" ]
    end

    def self.track_setup(task)
      new(Railtree.identity, roles: development_roles).track_setup(task)
    end

    # Single-boot pre-setup used before bin/setup --skip-server (combines
    # orphan/replacement pruning + copy reset + clone/seeded preparation).
    def self.pre_setup!(reset: false)
      DatabaseUrls.require_isolation!
      raise Error, "Setup requires a linked development checkout" unless Rails.env.development? && Railtree.current

      copied = Registry.new(Railtree.current, Railtree.config).copied_primary?
      copy_setup = Railtree.config.copy? || (reset && copied)

      if copy_setup
        if reset
          reset!
        elsif Railtree.config.prune?
          prepare_cleanup!
        end
        prepare_copy! if Railtree.config.copy?
      elsif Railtree.config.prune?
        prepare_cleanup!
      end
    end

    # Single-boot development setup when Railtree owns database preparation
    # (no custom setup.command and no bin/setup --skip-server).
    def self.setup!(reset: false)
      DatabaseUrls.require_isolation!
      raise Error, "Setup requires a linked development checkout" unless Rails.env.development? && Railtree.current

      copied = Registry.new(Railtree.current, Railtree.config).copied_primary?
      copy_setup = Railtree.config.copy? || (reset && copied)

      if copy_setup
        if reset
          reset!
        elsif Railtree.config.prune?
          prepare_cleanup!
        end
        prepare_copy! if Railtree.config.copy?
        reset = false
      elsif Railtree.config.prune?
        prepare_cleanup!
      end

      task_name = reset ? "db:reset" : "db:prepare"
      task = Rake::Task[task_name]
      if Railtree.config.prune? || Railtree.config.copy?
        databases = new(Railtree.identity, roles: development_roles)
        before = databases.prepare_metadata_tracking
      end
      task.invoke
      databases&.initialize_created_metadata(before) if before
      Rake::Task["db:seed"].invoke if Railtree.config.seed? && !reset
    end

    def self.prepare_copy!
      if Railtree.config.database_strategy == "clone"
        require_relative "database_cloner"
        DatabaseCloner.new.run
      else
        require_relative "seeded_template"
        SeededTemplate.new.run
      end
    end

    def self.prepare_cleanup!
      registry = Registry.new(Railtree.current, Railtree.config)
      targets = registry.run("prepare")
      return if targets.empty?

      run("prepare")
    rescue Error => error
      if registry.run("prepare").include?(Railtree.current.root)
        raise Error, "Previous checkout cleanup failed. Resolve the problem and retry bin/worktree."
      end
      warn "Orphan cleanup failed (#{error.message}). Retry bin/worktree prune."
    end

    def self.reset!
      DatabaseUrls.require_isolation!
      raise Error, "Reset requires a linked development checkout" unless Rails.env.development? && Railtree.current
      configs = ActiveRecord::Base.configurations
      roles = development_roles
      unless configs.configs_for(env_name: "test").reject { |db| external?(db) }.map(&:name) == [ "primary" ]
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
      store = StateStore.new(Railtree.current, Railtree.config)
      FileUtils.rm_f(store.setup_marker_path)
      Registry.new(Railtree.current, Railtree.config).reset do |entry, verify|
        databases = new(Railtree.identity, roles:, server: entry["server"])
        databases.drop!(cloned_primary: Registry.primary_clone?(entry), reset: true, &verify)
      end
    end

    def self.run(action, dry_run: false)
      raise Error, "Worktree cleanup requires development" unless Rails.env.development?
      registry = Registry.new(GitWorktree.new(Rails.root), Railtree.config)
      registry.run(action, dry_run:) do |entry, verify|
        identity = entry.fetch("identity")
        unless entry["server"]
          raise Error, "No recorded PostgreSQL server for #{identity}. Cannot verify whether its databases are already absent. " \
            "Run bin/worktree setup with database.prune enabled in the original checkout, or review the orphan manually if it is gone."
        end
        databases = new(identity, roles: entry.fetch("databases"), server: entry.fetch("server"))
        databases.drop!(cloned_primary: Registry.primary_clone?(entry), dry_run:, &verify)
      end
    end

    def initialize(identity, config = Railtree.config, roles: nil, server: nil)
      DatabaseUrls.require_isolation!
      raise Error, "Invalid worktree identity" unless /\A[a-z0-9_]{1,8}_[0-9a-f]{8}\z/.match?(identity)

      @server = server
      roles ||= self.class.development_roles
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

      adapter = build_adapter(original.configuration_hash)
      verify_configuration!(adapter)
      adapter.connect("postgres") do
        @server = adapter.server
        registry = Registry.new(Railtree.current, Railtree.config)
        roles = self.class.development_roles
        registry.record_setup(@server, roles, setup_id: ENV["RAILTREE_SETUP_ID"])
      end

      @server
    end

    def prepare_metadata_tracking
      original = ActiveRecord::Base.connection_db_config
      if Railtree.config.prune?
        return nil unless register_setup
      else
        begin
          verify_configuration!(build_adapter(original.configuration_hash))
        rescue Error
          return nil
        end
      end
      adapter = build_adapter(original.configuration_hash)
      adapter.connect("postgres") { |connection| existing_oids(connection) }
    end

    # Initializes Rails internal metadata only for databases newly created or
    # recreated during db:prepare / db:reset that are still empty.
    def initialize_created_metadata(before)
      original = ActiveRecord::Base.connection_db_config
      return unless original.adapter == "postgresql"

      adapter = build_adapter(original.configuration_hash)
      after = adapter.connect("postgres") { |connection| existing_oids(connection) }
      after.each do |name, oid|
        next if before[name] == oid
        adapter.connect(name) do |connection|
          metadata = connection.pool.internal_metadata
          next if metadata.table_exists? || connection.data_sources.any?
          metadata.create_table_and_set_flags(environment_for(name))
        end
      end
    end

    # Used when external bin/setup or bin/rails db:prepare runs in a separate process
    # (e.g. test DB preparation or custom setup.command).
    def track_setup(task)
      before = prepare_metadata_tracking
      return unless before

      task.enhance do
        initialize_created_metadata(before)
      end
    end

    def drop!(cloned_primary: false, reset: false, dry_run: false)
      raise Error, "Worktree cleanup requires development" unless Rails.env.development?
      original = ActiveRecord::Base.connection_db_config
      adapter = build_adapter(original.configuration_hash)
      verify_configuration!(adapter)
      raise Error, "No recorded PostgreSQL server" unless @server || reset

      release_target_connections
      remaining = inventory(adapter)
      yield
      if remaining.empty?
        puts "Worktree databases for #{@primary} are already absent on the verified PostgreSQL server."
        return
      end
      remaining.each { |name, oid| adapter.verify_environment!(name, oid, environment_for(name)) }

      callback = Rails.application.config.railtree.before_database_drop
      if callback && remaining.key?(@primary)
        yield
        oid = remaining.fetch(@primary)
        adapter.verify_environment!(@primary, oid, environment_for(@primary), use_primary: !dry_run) do |metadata, connection|
          # The cleanup branch may see a different schema's metadata table.
          if cloned_primary || metadata[:railtree_cloned_from]
            unless prepared_primary?(adapter, metadata, connection, oid)
              raise Error, "Cannot run before_database_drop on cloned primary #{@primary}. Cannot verify clone preparation."
            end
          end
          invoke_callback(callback, connection) unless dry_run
        end
      elsif callback
        warn "Skipping before_database_drop: #{@primary} is already absent"
      end

      # Drop the primary first. If interrupted after that, a retry can finish
      # the remaining databases without invoking the application again.
      ordered = remaining.keys.sort_by { |name| name == @primary ? 0 : 1 }
      if dry_run
        ordered.each { |name| puts "Would drop #{name}" }
        return
      end

      ordered.each do |name|
        adapter.verify_environment!(name, remaining.fetch(name), environment_for(name))
        adapter.connect("postgres") do |connection|
          yield
          raise Error, "Database inventory changed for #{@primary}" unless remaining == targets(adapter, connection)
          connection.drop_database(name)
          puts "Dropped #{name}"
        end
        remaining.delete(name)
      end
      raise Error, "Databases reappeared for #{@primary}" unless inventory(adapter).empty?
    end

    private
      def build_adapter(config_hash)
        Adapters::PostgreSQL.new(config_hash, server: @server)
      end

      # Initializers can leave idle sessions in the application's own pools.
      # Leave open transactions and connections held by other threads alone.
      def release_target_connections
        ActiveRecord::Base.connection_handler.each_connection_pool do |pool|
          next unless pool.db_config.adapter == "postgresql" && environment_for(pool.db_config.database.to_s)
          pool.release_connection unless pool.active_connection?&.transaction_open?
          pool.flush!
        end
      end

      # Check the authorization recorded on this copy, even if the checkout
      # has since switched strategies or the template has been removed.
      def prepared_primary?(adapter, metadata, connection, oid)
        source = metadata[:railtree_cloned_from]
        return false unless source

        options = Rails.application.config.railtree
        stamp = adapter.preparation_stamp(connection, @primary, oid)
        recorded = metadata[:railtree_prepared_primary]
        (options.prepare_primary_clone && recorded == stamp) ||
          (options.seeded_template_safe_to_copy == true && recorded == "seeded:#{source}:#{stamp}")
      end

      def invoke_callback(callback, connection)
        reset_models
        callback.arity.zero? ? callback.call : callback.call(connection)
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

      def verify_configuration!(adapter)
        configs = ActiveRecord::Base.configurations.configs_for(include_hidden: true)
        local, others = configs.partition { |db| ISOLATED_ENVIRONMENTS.include?(db.env_name) }
        # Cleanup never targets an external database, wherever it lives. One that
        # shares a worktree database still has to be disconnected before the drop.
        local.reject! { |db| self.class.external?(db) }
        unless adapter.config[:adapter] == "postgresql" && local.all? { |db| db.adapter == "postgresql" }
          raise Error, "Worktree cleanup supports PostgreSQL only"
        end
        if others.any? { |db| environment_for(db.database.to_s) }
          raise Error, "Database is also configured outside development and test"
        end

        endpoints = local.map do |db|
          unless db.database == Railtree.database(db.env_name, db.name)
            raise Error, "Unexpected #{db.env_name} database for #{db.name}"
          end
          adapter.local_endpoint(db.configuration_hash)
        end
        primary = local.find { |db| db.env_name == Rails.env && db.name == "primary" }
        unless endpoints.uniq.one? && adapter.config == primary&.configuration_hash
          raise Error, "Worktree databases must share a local PostgreSQL server"
        end
      end

      def existing_oids(connection)
        names = (@development + [ @test ]).map { |name| connection.quote(name) }
        connection.select_rows(<<~SQL).to_h
          SELECT datname, oid FROM pg_catalog.pg_database
           WHERE datname IN (#{names.join(", ")})
        SQL
      end

      def inventory(adapter)
        adapter.connect("postgres") { |connection| targets(adapter, connection) }
      end

      def targets(adapter, connection)
        names = (@development + [ @test ]).map { |name| connection.quote(name) }
        rows = connection.select_rows(<<~SQL)
          SELECT datname, oid, pg_get_userbyid(datdba) = current_user, #{adapter.active_sessions_sql}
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
