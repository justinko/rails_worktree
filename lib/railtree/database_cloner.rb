require "open3"
require_relative "postgresql_copy"

module Railtree
  # Runs in its own Rails task under the checkout lock. Only a verified copy
  # gets the final name, so db:prepare never sees a half-restored database.
  class DatabaseCloner
    include PostgreSQLCopy

    def run(validate_only: false)
      DatabaseUrls.require_isolation!
      original = ActiveRecord::Base.connection_db_config
      roles = selected_roles
      if !validate_only && Railtree.config.clone_on_busy == "fail"
        roles.each do |role|
          @config = role.configuration_hash
          check_idle_source!(role)
        end
        ActiveRecord::Base.establish_connection(original) if original
      end
      @server = Databases.new(Railtree.identity).register_setup if Railtree.config.prune? && !validate_only
      roles.each do |role|
        @config = role.configuration_hash
        copy(role, validate_only:)
      end
    ensure
      ActiveRecord::Base.establish_connection(original) if original
    end

    private
      def selected_roles
        names = Railtree.config.clone_roles
        options = Rails.application.config.railtree
        if names.include?("primary") && options.before_database_drop && !options.prepare_primary_clone
          raise Error, "Cannot clone primary with before_database_drop without prepare_primary_clone. Copied records can reference the main checkout's resources."
        end

        configs = ActiveRecord::Base.configurations.configs_for(include_hidden: true)
        roles = names.uniq.map do |name|
          role = configs.find { |db| db.env_name == "development" && db.name == name }
          unless role && role.adapter == "postgresql" && role.database_tasks? && !role.replica?
            raise Error, "Cannot clone #{name}. Select a managed PostgreSQL development writer."
          end
          unless role.database == Railtree.database("development", name)
            raise Error, "Cloning requires conventional Railtree names for development.#{name}"
          end
          source = Railtree.config.database("development", name)
          if configs.any? { |db| db.env_name != "development" && [source, role.database].include?(db.database) }
            raise Error, "Clone source or destination for #{name} is also configured outside development"
          end
          role
        end
        unless roles.map { |role| local_endpoint(role.configuration_hash) }.uniq.one?
          raise Error, "Cloned databases must share a local PostgreSQL server"
        end
        roles
      end

      def copy(role, validate_only:)
        source = Railtree.config.database("development", role.name)
        target = role.database
        source_oid = connect("postgres") do |connection|
          if !validate_only && database(connection, target)
            puts "Keeping existing #{target}"
            return
          end
          info = database(connection, source)
          if info && validate_only && Railtree.config.clone_on_busy == "fail" && !info["sessions"].zero?
            refuse_busy!(connection, source, info.fetch("oid"))
          end
          info&.fetch("oid")
        end
        unless source_oid
          puts "#{source} is missing. Rails will prepare #{target} normally."
          return
        end
        verify_environment!(source, source_oid, "development") do |metadata, connection|
          verify_schema!(role, source, metadata, connection) if validate_only
        end
        return if validate_only

        strategy = temporary_oid = nil
        temporary = "railtree_clone_#{SecureRandom.hex(12)}"
        connect("postgres") do |connection|
          state = wait_until_idle(connection, source, source_oid)
          raise Error, "Database changed for #{source}" if state == :changed
          refuse_busy!(connection, source, source_oid) if state == :busy && Railtree.config.clone_on_busy == "fail"

          # Defer Ctrl-C until we know which database this process created.
          Thread.handle_interrupt(Interrupt => :never) do
            strategy = template_copy(connection, source, temporary) if state == :idle
            if strategy || Railtree.config.clone_on_busy == "dump"
              create_restore_database(connection, source_oid, temporary) unless strategy
              temporary_oid = database(connection, temporary).fetch("oid")
            end
          end
          refuse_busy!(connection, source, source_oid) unless strategy || Railtree.config.clone_on_busy == "dump"
          unless strategy
            clients = active_clients(connection, source_oid)
            details = clients.any? ? " (#{clients.join(", ")})" : ""
            puts "#{source} has active connections#{details}. Copying with pg_dump and pg_restore."
            dump_and_restore(connection, source, temporary)
          end
        end

        verify_environment!(temporary, temporary_oid, "development") do |metadata, connection|
          verify_schema!(role, source, metadata, connection)
          mark_copy(metadata, connection, target, temporary_oid, source, primary: role.name == "primary")
        end
        connect("postgres") do |connection|
          verify_temporary!(connection, temporary, temporary_oid)
          raise Error, "Source changed for #{source}" unless database(connection, source)&.fetch("oid") == source_oid
          if role.name == "primary"
            Registry.new(Railtree.current, Railtree.config).protect_primary_clone(@server)
          end
          connection.execute(<<~SQL)
            ALTER DATABASE #{connection.quote_table_name(temporary)} RENAME TO #{connection.quote_table_name(target)}
          SQL
          temporary_oid = nil
        end
        puts "Copied #{source} to #{target} using #{strategy || 'pg_dump/pg_restore'}"
      ensure
        if temporary_oid
          connect("postgres") do |connection|
            verify_temporary!(connection, temporary, temporary_oid)
            connection.drop_database(temporary)
          end
        end
      end

      def check_idle_source!(role)
        source = Railtree.config.database("development", role.name)
        connect("postgres") do |connection|
          next if database(connection, role.database)
          info = database(connection, source)
          refuse_busy!(connection, source, info.fetch("oid")) if info && !info["sessions"].zero?
        end
      end

      def active_clients(connection, source_oid)
        connection.select_values(<<~SQL)
          SELECT DISTINCT COALESCE(NULLIF(application_name, ''), backend_type, 'unknown session')
          FROM pg_catalog.pg_stat_activity
          WHERE datid = #{connection.quote(source_oid)}
            AND backend_type IS DISTINCT FROM 'autovacuum worker'
          ORDER BY 1
        SQL
      end

      def refuse_busy!(connection, source, source_oid)
        clients = active_clients(connection, source_oid)
        by = clients.any? ? " by #{clients.join(", ")}" : ""
        raise Error, "#{source} is in use#{by}. Close those sessions and retry, or set clone_on_busy: dump in #{Config::FILE}."
      end

      def verify_schema!(role, source, metadata, connection)
        raise Error, "Cloning requires Rails metadata" unless metadata.enabled?
        # Match db:prepare's initialization check before publishing the copy.
        return if connection.pool.schema_migration.table_exists?

        dump = ActiveRecord::Tasks::DatabaseTasks.schema_dump_path(role)
        if dump && File.exist?(dump)
          raise Error, "Cannot clone #{source} without a migration table. Rails would reload #{dump} over the copied data."
        end
      end

      def create_restore_database(connection, source_oid, temporary)
        # Provider columns vary by server version. PostgreSQL 17 renamed
        # daticulocale to datlocale and added the builtin provider.
        settings = connection.select_one(<<~SQL)
          SELECT pg_encoding_to_char(encoding) AS encoding, datcollate, datctype,
                 to_jsonb(d)->>'datlocprovider' AS provider,
                 COALESCE(to_jsonb(d)->>'datlocale', to_jsonb(d)->>'daticulocale') AS locale,
                 to_jsonb(d)->>'daticurules' AS rules
          FROM pg_catalog.pg_database d WHERE oid = #{connection.quote(source_oid)}
        SQL
        raise Error, "Clone source disappeared" unless settings
        options = {
          "ENCODING" => settings["encoding"],
          "LC_COLLATE" => settings["datcollate"],
          "LC_CTYPE" => settings["datctype"]
        }
        case settings["provider"]
        when "i"
          options["LOCALE_PROVIDER"] = "icu"
          options["ICU_LOCALE"] = settings.fetch("locale")
          options["ICU_RULES"] = settings["rules"] if settings["rules"]
        when "b"
          options["LOCALE_PROVIDER"] = "builtin"
          options["BUILTIN_LOCALE"] = settings.fetch("locale")
        when "c"
          options["LOCALE_PROVIDER"] = "libc"
        when nil # Servers before PostgreSQL 15 only support libc.
        else
          raise Error, "Unsupported PostgreSQL locale provider"
        end
        clauses = options.map { |key, value| "#{key} = #{connection.quote(value)}" }
        connection.execute("CREATE DATABASE #{connection.quote_table_name(temporary)} TEMPLATE template0 #{clauses.join(' ')}")
      end

      def dump_and_restore(connection, source, temporary)
        pg = connection.raw_connection
        # Let libpq supply the environment variable names for this version.
        # Keep the verified endpoint and the explicit database arguments.
        env = pg.conninfo.each_with_object({}) do |option, values|
          key = option[:envvar]
          next unless key && option[:val]
          next if %w[PGDATABASE PGSERVICE PGHOSTADDR].include?(key)
          values[key] = option[:val]
        end
        env.merge!("PGHOST" => pg.host, "PGPORT" => pg.port.to_s, "PGUSER" => pg.user, "PGPASSWORD" => pg.pass)
        # Wait for the restore connection to close before removing an interrupted copy.
        statuses = Thread.handle_interrupt(Interrupt => :never) do
          Open3.pipeline(
            [env, "pg_dump", "--no-password", "--format=custom", "--compress=0", source],
            [env, "pg_restore", "--no-password", "--no-owner", "--no-acl", "--exit-on-error", "--dbname", temporary]
          )
        end
        raise Error, "pg_dump or pg_restore failed while copying #{source}" unless statuses.all?(&:success?)
      rescue Errno::ENOENT
        raise Error, "Install PostgreSQL client tools (pg_dump and pg_restore) or disconnect sessions from #{source} and retry"
      end
  end
end
