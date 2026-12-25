require_relative "../registry"
require_relative "client"
require_relative "copy_guard"

module Railtree
  module PostgreSQL
    # Manages a single worktree's PostgreSQL database set: setup registration,
    # OID-based empty metadata initialization, and verified database drops.
    class Cleaner
      def self.development_roles(config = Railtree.config)
        ActiveRecord::Base.configurations.configs_for(env_name: "development")
          .reject { |db| config.database.external_role?(db) }
          .map(&:name) - [ "primary" ]
      end

      def initialize(identity, config = Railtree.config, roles: nil, server: nil)
        DatabaseUrls.require_isolation!
        raise Error, "Invalid worktree identity" unless /\A[a-z0-9_]{1,8}_[0-9a-f]{8}\z/.match?(identity)

        @config = config
        @target = Target.new(config.name, identity, "development")
        @server = server
        roles ||= self.class.development_roles(config)
        @primary = config.database_name("development", identity:)
        @development = [ @primary ] + roles.map { |role| config.database_name("development", role, identity:) }
        @test = config.database_name("test", identity:)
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

        client = build_client(original.configuration_hash)
        verify_configuration!(client)
        client.connect("postgres") do
          @server = client.server
          registry = Registry.new(Railtree.current, @config)
          registry.record_setup(@server, self.class.development_roles(@config), setup_id: Env.setup_id)
        end

        @server
      end

      def prepare_metadata_tracking
        original = ActiveRecord::Base.connection_db_config
        if @config.database.prune?
          return nil unless register_setup
        else
          begin
            verify_configuration!(build_client(original.configuration_hash))
          rescue Error
            return nil
          end
        end
        client = build_client(original.configuration_hash)
        client.connect("postgres") { |connection| existing_oids(connection) }
      end

      # Initializes Rails internal metadata only for databases newly created or
      # recreated during db:prepare / db:reset that are still empty.
      def initialize_created_metadata(before)
        original = ActiveRecord::Base.connection_db_config
        return unless original.adapter == "postgresql"

        client = build_client(original.configuration_hash)
        after = client.connect("postgres") { |connection| existing_oids(connection) }
        after.each do |name, oid|
          next if before[name] == oid
          client.connect(name) do |connection|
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
        client = build_client(original.configuration_hash)
        verify_configuration!(client)
        raise Error, "No recorded PostgreSQL server" unless @server || reset

        release_target_connections
        remaining = inventory(client)
        yield
        if remaining.empty?
          puts "Worktree databases for #{@primary} are already absent on the verified PostgreSQL server."
          return
        end
        remaining.each { |name, oid| client.verify_environment!(name, oid, environment_for(name)) }

        callback = Rails.application.config.railtree.before_database_drop
        if callback && remaining.key?(@primary)
          yield
          oid = remaining.fetch(@primary)
          client.verify_environment!(@primary, oid, environment_for(@primary), use_primary: !dry_run) do |metadata, connection|
            # The cleanup branch may see a different schema's metadata table.
            if cloned_primary || metadata[:railtree_cloned_from]
              unless CopyGuard.prepared_primary?(metadata, connection, target: @primary, oid:)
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
          client.verify_environment!(name, remaining.fetch(name), environment_for(name))
          client.connect("postgres") do |connection|
            yield
            raise Error, "Database inventory changed for #{@primary}" unless remaining == targets(client, connection)
            connection.drop_database(name)
            puts "Dropped #{name}"
          end
          remaining.delete(name)
        end
        raise Error, "Databases reappeared for #{@primary}" unless inventory(client).empty?
      end

      private
        def build_client(config_hash)
          Client.new(config_hash, server: @server)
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

        def invoke_callback(callback, connection)
          reset_models
          callback.call(connection, @target)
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

        def verify_configuration!(client)
          configs = ActiveRecord::Base.configurations.configs_for(include_hidden: true)
          local, others = configs.partition { |db| ISOLATED_ENVIRONMENTS.include?(db.env_name) }
          # Cleanup never targets an external database, wherever it lives. One that
          # shares a worktree database still has to be disconnected before the drop.
          local.reject! { |db| @config.database.external_role?(db) }
          unless client.config[:adapter] == "postgresql" && local.all? { |db| db.adapter == "postgresql" }
            raise Error, "Worktree cleanup supports PostgreSQL only"
          end
          if others.any? { |db| environment_for(db.database.to_s) }
            raise Error, "Database is also configured outside development and test"
          end

          endpoints = local.map do |db|
            unless db.database == Railtree.database(db.env_name, db.name)
              raise Error, "Unexpected #{db.env_name} database for #{db.name}"
            end
            client.local_endpoint(db.configuration_hash)
          end
          primary = local.find { |db| db.env_name == Rails.env && db.name == "primary" }
          unless endpoints.uniq.one? && client.config == primary&.configuration_hash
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

        def inventory(client)
          client.connect("postgres") { |connection| targets(client, connection) }
        end

        def targets(client, connection)
          names = (@development + [ @test ]).map { |name| connection.quote(name) }
          rows = connection.select_rows(<<~SQL)
            SELECT datname, oid, pg_get_userbyid(datdba) = current_user, #{client.active_sessions_sql}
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
end
