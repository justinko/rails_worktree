require_relative "databases"
require "securerandom"

module Railtree
  module PostgreSQLCopy
    include PostgreSQLConnection

    private
      def mark_copy(metadata, connection, target, oid, source, primary:, seeded: false)
        options = Rails.application.config.try(:railtree)
        prepare = options&.prepare_primary_clone
        if primary && prepare
          stamp = preparation_stamp(connection, target, oid)
          raise Error, "prepare_primary_clone failed" if prepare.call(connection) == false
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
