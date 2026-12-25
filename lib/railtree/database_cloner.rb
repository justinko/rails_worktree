require "securerandom"
require_relative "databases"
require_relative "adapters/postgresql"
require_relative "upload_copier"

module Railtree
  # Copies main-checkout PostgreSQL development databases under the checkout lock.
  # Only a verified copy gets the final name, so db:prepare never sees a
  # half-restored database.
  class DatabaseCloner
    def run
      DatabaseUrls.require_isolation!
      roles = selected_roles
      @server = nil
      if Railtree.config.clone_on_busy == "fail"
        each_role(roles) { |adapter, role| check_source!(adapter, role) }
      end
      register_setup
      each_role(roles) { |adapter, role| copy(adapter, role) }
    end

    # Validate secondary sources first, then keep the prepared primary through
    # cleanup so prepare_primary_clone and upload validation run once on the
    # exact copy we publish.
    def reset(&cleanup)
      DatabaseUrls.require_isolation!
      roles = selected_roles
      @server = nil
      primary, others = roles.partition { |role| role.name == "primary" }
      each_role(others) { |adapter, role| check_source!(adapter, role, reset: true) }

      run_cleanup = -> {
        cleanup.call
        register_setup
      }
      if primary.empty?
        run_cleanup.call
      else
        each_role(primary) { |adapter, role| copy(adapter, role, reset: true, &run_cleanup) }
      end
      each_role(others) { |adapter, role| copy(adapter, role) }
    end

    private
      def register_setup
        @server = Databases.new(Railtree.identity, server: @server).register_setup if Railtree.config.prune?
      end

      def each_role(roles)
        roles.each do |role|
          adapter = Adapters::PostgreSQL.new(role.configuration_hash, server: @server)
          yield adapter, role
          @server ||= adapter.server
        end
      end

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
          if configs.any? { |db| db.env_name != "development" && [ source, role.database ].include?(db.database) }
            raise Error, "Clone source or destination for #{name} is also configured outside development"
          end
          role
        end
        unless roles.map { |role| Adapters::PostgreSQL.local_endpoint(role.configuration_hash) }.uniq.one?
          raise Error, "Cloned databases must share a local PostgreSQL server"
        end
        roles
      end

      def copy(adapter, role, reset: false, &cleanup)
        source = Railtree.config.database("development", role.name)
        target = role.database
        source_oid = adapter.connect("postgres") do |connection|
          if !reset && adapter.database(connection, target)
            puts "Keeping existing #{target}"
            return
          end
          adapter.database(connection, source)&.fetch("oid")
        end
        @server ||= adapter.server
        unless source_oid
          puts "#{source} is missing. Rails will prepare #{target} normally."
          cleanup&.call
          return
        end
        adapter.verify_environment!(source, source_oid, "development")

        strategy = temporary_oid = nil
        temporary = "railtree_clone_#{SecureRandom.hex(12)}"
        adapter.connect("postgres") do |connection|
          state = adapter.wait_until_idle(connection, source, source_oid)
          raise Error, "Database changed for #{source}" if state == :changed
          refuse_busy!(adapter, connection, source, source_oid) if state == :busy && Railtree.config.clone_on_busy == "fail"

          # Defer Ctrl-C until we know which database this process created.
          Thread.handle_interrupt(Interrupt => :never) do
            strategy = adapter.template_copy(connection, source, temporary) if state == :idle
            if strategy || Railtree.config.clone_on_busy == "dump"
              adapter.create_restore_database(connection, source_oid, temporary) unless strategy
              temporary_oid = adapter.database(connection, temporary).fetch("oid")
            end
          end
          refuse_busy!(adapter, connection, source, source_oid) unless strategy || Railtree.config.clone_on_busy == "dump"
          unless strategy
            clients = adapter.active_clients(connection, source_oid)
            details = clients.any? ? " (#{clients.join(", ")})" : ""
            puts "#{source} has active connections#{details}. Copying with pg_dump and pg_restore."
            adapter.dump_and_restore(connection, source, temporary)
          end
        end

        uploads = UploadCopier.new(Railtree.current) if role.name == "primary" && Railtree.config.copy_uploads?
        adapter.verify_environment!(temporary, temporary_oid, "development") do |metadata, connection|
          verify_schema!(role, source, metadata, connection)
          adapter.mark_copy(metadata, connection, target, temporary_oid, source, primary: role.name == "primary")
          if cleanup
            uploads&.validate!(connection)
            cleanup.call
          end
          uploads&.copy!(connection)
        end
        adapter.connect("postgres") do |connection|
          adapter.verify_temporary!(connection, temporary, temporary_oid)
          raise Error, "Source changed for #{source}" unless adapter.database(connection, source)&.fetch("oid") == source_oid
          if role.name == "primary"
            Registry.new(Railtree.current, Railtree.config).protect_primary_clone(adapter.server)
          end
          Thread.handle_interrupt(Interrupt => :never) do
            adapter.rename_database(connection, temporary, target)
            temporary_oid = nil
          end
        end
        uploads&.report
        puts "Copied #{source} to #{target} using #{strategy || "pg_dump/pg_restore"}"
      ensure
        if temporary_oid
          uploads&.rollback
          adapter.connect("postgres") do |connection|
            adapter.verify_temporary!(connection, temporary, temporary_oid)
            connection.drop_database(temporary)
          end
        end
      end

      def check_source!(adapter, role, reset: false)
        source = Railtree.config.database("development", role.name)
        oid = adapter.connect("postgres") do |connection|
          next if !reset && adapter.database(connection, role.database)
          info = adapter.database(connection, source)
          next unless info
          if Railtree.config.clone_on_busy == "fail" && !info["sessions"].zero?
            refuse_busy!(adapter, connection, source, info.fetch("oid"))
          end
          info.fetch("oid")
        end
        return unless reset && oid

        adapter.verify_environment!(source, oid, "development") do |metadata, connection|
          verify_schema!(role, source, metadata, connection)
        end
      end

      def refuse_busy!(adapter, connection, source, source_oid)
        clients = adapter.active_clients(connection, source_oid)
        by = clients.any? ? " by #{clients.join(", ")}" : ""
        raise Error, "#{source} is in use#{by}. Close those sessions and retry, or set database.clone.on_busy: dump in #{Config::FILE}."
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
  end
end
