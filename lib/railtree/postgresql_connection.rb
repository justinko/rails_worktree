module Railtree
  # The caller supplies the role configuration and restores the original pool.
  # Pin every connection in one operation to the same local cluster.
  module PostgreSQLConnection
    private
      def local_endpoint(settings)
        host = (settings[:host] || ENV["PGHOST"]).to_s
        socket = host.start_with?("/") && !host.include?(",")
        unless (host.empty? || socket || %w[localhost 127.0.0.1 ::1].include?(host)) &&
            !settings[:hostaddr] && !settings[:service] && !ENV["PGHOSTADDR"] && !ENV["PGSERVICE"]
          raise Error, "Refusing remote or ambiguous PostgreSQL endpoint"
        end
        [ host, (settings[:port] || ENV["PGPORT"]).to_s ]
      end
      module_function :local_endpoint

      def connect(name)
        pool = ActiveRecord::Base.establish_connection(@config.merge(database: name))
        pool.with_connection do |connection|
          address = connection.select_value("SELECT host(inet_server_addr())")
          unless connection.current_database == name && [ nil, "127.0.0.1", "::1" ].include?(address)
            raise Error, "Unexpected PostgreSQL connection for #{name}"
          end
          server = connection.select_value("SELECT system_identifier::text FROM pg_catalog.pg_control_system()")
          raise Error, "Cannot verify PostgreSQL server for #{name}" if server.blank?
          @server ||= server
          raise Error, "PostgreSQL server changed for #{name}" unless @server == server
          yield connection
        end
      end

      # Bind preparation to this database and the schema lookup used by the
      # callback. A restored backup or a different search path needs review.
      def preparation_stamp(connection, target, oid)
        [target, oid, connection.select_value("SELECT current_schemas(false)::text")].join(":")
      end

      # PostgreSQL stops autovacuum workers itself before copying, renaming or
      # dropping a database, so only other sessions make one busy. A user who
      # may not see a session's type sees NULL and still counts it.
      def active_sessions_sql(oid = "d.oid")
        "(SELECT count(*) FROM pg_catalog.pg_stat_activity " \
          "WHERE datid = #{oid} AND backend_type IS DISTINCT FROM 'autovacuum worker')"
      end

      def verify_environment!(name, oid, environment = environment_for(name))
        connect(name) do |connection|
          actual = connection.select_value("SELECT oid FROM pg_database WHERE datname = current_database()")
          raise Error, "Database changed for #{name}" unless actual == oid
          metadata = connection.pool.internal_metadata
          unless metadata.table_exists? && metadata[:environment] == environment
            raise Error, "Missing or unexpected Rails environment metadata in #{name}"
          end
          yield metadata, connection if block_given?
        end
      end
  end
end
