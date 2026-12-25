require "json"
require "open3"
require "securerandom"
require_relative "base"

module Railtree
  module Adapters
    # PostgreSQL adapter for verified worktree cleanup, cloning, and seeded templates.
    # Uses a private ConnectionHandler for admin/maintenance operations so
    # ActiveRecord::Base's global pool is never clobbered except inside explicit
    # with_primary_connection blocks for user-land Rails code.
    class PostgreSQL < Base
      TEMPLATE_SCHEMA_VERSION = 2

      def self.local_endpoint(settings)
        host = (settings[:host] || ENV["PGHOST"]).to_s
        socket = host.start_with?("/") && !host.include?(",")
        unless (host.empty? || socket || %w[localhost 127.0.0.1 ::1].include?(host)) &&
            !settings[:hostaddr] && !settings[:service] && !ENV["PGHOSTADDR"] && !ENV["PGSERVICE"]
          raise Error, "Refusing remote or ambiguous PostgreSQL endpoint"
        end
        [ host, (settings[:port] || ENV["PGPORT"]).to_s ]
      end

      def local_endpoint(settings = @config)
        self.class.local_endpoint(settings)
      end

      # Opens an isolated connection to +name+ without touching ActiveRecord::Base.
      # Disconnects immediately on block exit so PostgreSQL never sees a lingering
      # pooled admin session.
      def connect(name)
        handler = ActiveRecord::ConnectionAdapters::ConnectionHandler.new
        pool = handler.establish_connection(@config.merge(database: name), owner_name: "Railtree::Adapters::PostgreSQL")
        pool.with_connection do |connection|
          verify_connection!(connection, name)
          yield connection
        end
      ensure
        handler&.clear_all_connections!
      end

      # Temporarily switches ActiveRecord::Base to +name+ for user-land Rails code
      # (before_database_drop, schema loading, migrations, seeds) and restores the
      # original connection configuration afterward.
      def with_primary_connection(name)
        original = ActiveRecord::Base.connection_db_config
        pool = ActiveRecord::Base.establish_connection(@config.merge(database: name))
        pool.with_connection do |connection|
          verify_connection!(connection, name)
          yield connection
        end
      ensure
        ActiveRecord::Base.establish_connection(original) if original
      end

      # PostgreSQL stops autovacuum workers itself before copying, renaming, or
      # dropping a database, so only other sessions make one busy. A user who
      # may not see a session's type sees NULL and still counts it.
      def active_sessions_sql(oid = "d.oid")
        "(SELECT count(*) FROM pg_catalog.pg_stat_activity " \
          "WHERE datid = #{oid} AND backend_type IS DISTINCT FROM 'autovacuum worker')"
      end

      # Bind preparation to this database and the schema lookup used by the
      # callback. A restored backup or a different search path needs review.
      def preparation_stamp(connection, target, oid)
        [ target, oid, connection.select_value("SELECT current_schemas(false)::text") ].join(":")
      end

      def verify_environment!(name, oid, environment, use_primary: false)
        opener = use_primary ? method(:with_primary_connection) : method(:connect)
        opener.call(name) do |connection|
          actual = connection.select_value("SELECT oid FROM pg_database WHERE datname = current_database()")
          raise Error, "Database changed for #{name}" unless actual == oid
          metadata = connection.pool.internal_metadata
          unless metadata.table_exists? && metadata[:environment] == environment
            raise Error, "Missing or unexpected Rails environment metadata in #{name}"
          end
          yield metadata, connection if block_given?
        end
      end

      def mark_copy(metadata, connection, target, oid, source, primary:, seeded: false, app: Railtree.config.name)
        options = Rails.application.config.try(:railtree)
        prepare = options&.prepare_primary_clone
        if primary && prepare
          stamp = preparation_stamp(connection, target, oid)
          result = if prepare.arity == 2
            prepare.call(connection, Target.new(app, Railtree.identity, "development"))
          else
            prepare.call(connection)
          end
          raise Error, "prepare_primary_clone failed" if result == false
          metadata[:railtree_prepared_primary] = stamp
        elsif seeded && options&.seeded_template_safe_to_copy == true
          metadata[:railtree_prepared_primary] = "seeded:#{source}:#{preparation_stamp(connection, target, oid)}"
        end
        metadata[:railtree_cloned_from] = source
      end

      def database(connection, name)
        row = connection.select_one(<<~SQL)
          SELECT oid, pg_get_userbyid(datdba) = current_user AS owned,
                 #{active_sessions_sql} AS sessions
          FROM pg_catalog.pg_database d WHERE datname = #{connection.quote(name)}
        SQL
        raise Error, "Another user owns #{name}" if row && !row["owned"]
        row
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

      def wait_until_idle(connection, name, oid)
        # A backend that just verified this database can still be disconnecting.
        # Wait only for the same owned database. Never terminate sessions.
        0.upto(20) do |attempt|
          info = database(connection, name)
          return :changed unless info && info["oid"] == oid
          return :idle if info["sessions"].zero?
          sleep 0.025 if attempt < 20
        end
        :busy
      end

      def verify_temporary!(connection, name, oid)
        return if wait_until_idle(connection, name, oid) == :idle
        raise Error, "Cannot verify temporary database #{name}. Review it manually."
      end

      def template_copy(connection, source, temporary)
        # Omit ENCODING so PostgreSQL inherits the source's encoding.
        sql = "CREATE DATABASE #{connection.quote_table_name(temporary)} TEMPLATE #{connection.quote_table_name(source)}"
        # ENOTSUP shares its SQLSTATE with unrelated failures. Only rely on
        # the message text when the server uses untranslated diagnostics.
        if !connection.select_value("SELECT 1 FROM pg_settings WHERE name = 'file_copy_method' AND 'clone' = ANY(enumvals)")
          reason = "clone unavailable"
        elsif !untranslated_messages?(connection)
          reason = "localized diagnostics"
        else
          connection.execute("SET file_copy_method = clone")
          begin
            connection.execute("#{sql} STRATEGY = FILE_COPY")
            return "PostgreSQL FILE_COPY (clone)"
          rescue ActiveRecord::StatementInvalid => error
            raise unless unsupported_clone?(error.cause)
            connection.execute("SET file_copy_method = copy")
            reason = "filesystem cloning unsupported"
          end
        end
        connection.execute(sql)
        "ordinary template copy (#{reason})"
      rescue ActiveRecord::StatementInvalid => error
        # A session can connect between our inventory and CREATE DATABASE.
        raise unless error.cause.is_a?(PG::ObjectInUse)
        nil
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
        connection.execute("CREATE DATABASE #{connection.quote_table_name(temporary)} TEMPLATE template0 #{clauses.join(" ")}")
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
            [ env, "pg_dump", "--no-password", "--format=custom", "--compress=0", source ],
            [ env, "pg_restore", "--no-password", "--no-owner", "--no-acl", "--exit-on-error", "--dbname", temporary ]
          )
        end
        raise Error, "pg_dump or pg_restore failed while copying #{source}" unless statuses.all?(&:success?)
      rescue Errno::ENOENT
        raise Error, "Install PostgreSQL client tools (pg_dump and pg_restore) or disconnect sessions from #{source} and retry"
      end

      def rename_database(connection, source, target)
        connection.execute(<<~SQL)
          ALTER DATABASE #{connection.quote_table_name(source)} RENAME TO #{connection.quote_table_name(target)}
        SQL
      end

      def write_template_metadata(connection, database_name, slot:, oid:, used:, artifacts:, created:, digest:)
        payload = JSON.generate({
          "railtree_template" => TEMPLATE_SCHEMA_VERSION,
          "server" => @server,
          "slot" => slot,
          "oid" => oid,
          "used" => used,
          "artifacts" => !!artifacts,
          "created" => created,
          "digest" => digest
        })
        connection.execute("COMMENT ON DATABASE #{connection.quote_table_name(database_name)} IS #{connection.quote(payload)}")
      end

      def read_template_metadata(connection, name, slot: name)
        row = database(connection, name)
        return nil unless row
        oid = row.fetch("oid")
        raw = connection.select_value(<<~SQL)
          SELECT shobj_description(oid, 'pg_database') FROM pg_database
          WHERE oid = #{connection.quote(oid)} AND datname = #{connection.quote(name)} AND NOT datallowconn AND NOT datistemplate
        SQL
        parsed = parse_template_metadata(raw)
        valid = parsed &&
          parsed["railtree_template"] == TEMPLATE_SCHEMA_VERSION &&
          parsed["server"] == @server &&
          parsed["slot"] == slot &&
          parsed["oid"] == oid &&
          parsed["used"].is_a?(Integer) && parsed["used"].positive? &&
          (parsed["artifacts"] == true || parsed["artifacts"] == false) &&
          parsed["created"].is_a?(Integer) && parsed["created"] >= 0 &&
          parsed["digest"].is_a?(String) && /\A[0-9a-f]{64}\z/.match?(parsed["digest"]) &&
          row["sessions"].zero?
        raise Error, "Refusing unverified template #{name}" unless valid

        {
          name: slot,
          oid: oid,
          files: parsed["artifacts"],
          used: parsed["used"],
          created: parsed["created"],
          digest: parsed["digest"]
        }
      end

      private
        def verify_connection!(connection, name)
          address = connection.select_value("SELECT host(inet_server_addr())")
          unless connection.current_database == name && [ nil, "127.0.0.1", "::1" ].include?(address)
            raise Error, "Unexpected PostgreSQL connection for #{name}"
          end
          server = connection.select_value("SELECT system_identifier::text FROM pg_catalog.pg_control_system()")
          raise Error, "Cannot verify PostgreSQL server for #{name}" if server.blank?
          @server ||= server
          raise Error, "PostgreSQL server changed for #{name}" unless @server == server
        end

        def parse_template_metadata(raw)
          return nil unless raw.is_a?(String)
          data = JSON.parse(raw)
          data if data.is_a?(Hash)
        rescue JSON::ParserError
          nil
        end

        # Most servers translate messages by default. Changing that for this
        # session needs a superuser or a granted SET privilege.
        def untranslated_messages?(connection)
          return true if %w[C POSIX].include?(connection.select_value("SHOW lc_messages"))
          connection.execute("SET lc_messages = 'C'")
          true
        rescue ActiveRecord::StatementInvalid => error
          raise unless error.cause.is_a?(PG::InsufficientPrivilege)
          false
        end

        # PostgreSQL reports ENOTSUP from clone_file as an internal error.
        # Never retry generic I/O, permission or disk space failures.
        def unsupported_clone?(cause)
          return false unless cause.is_a?(PG::InternalError) || cause.is_a?(PG::FeatureNotSupported)
          message = cause.result.error_field(PG::Result::PG_DIAG_MESSAGE_PRIMARY)
          message.match?(/\Acould not clone file .*: (?:operation not supported|not supported|function not implemented|(?:invalid )?cross-device link)\z/i)
        end
    end
  end
end
