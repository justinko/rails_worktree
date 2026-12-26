module Railtree
  # Keep authorized URLs in this process, out of the environment inherited
  # by other Rails commands.
  class DatabaseUrls
    COMMANDS = %w[console runner dbconsole].freeze
    USAGE = "Usage: bin/worktree exec [--roles=primary,queue] console|runner|dbconsole [arguments]"

    class << self
      attr_reader :current

      def run(arguments, roles: "primary")
        unless roles.match?(/\A[a-z0-9_]+(?:,[a-z0-9_]+)*\z/) && COMMANDS.include?(arguments.first)
          raise Error, USAGE
        end
        raise Error, "Cannot override database URLs during setup" if Env.managing?

        @current = new(roles.split(",").uniq)
        # Install the guard even if the application skips Bundler.require.
        require "rails"
        require_relative "railtie"
        ARGV.replace(arguments)
        load File.expand_path("bin/rails")
      end

      def activate_native!(database)
        return if current || Env.managing?
        return if database.url_overrides.empty? && database.server_url_overrides.empty?

        roles = native_roles(database)

        selected = roles.select do |role|
          url = url_for(role)
          url && resolve(url).database
        end
        return if selected.empty?

        @current = new(selected)
        $stderr.puts "Railtree: database URL overrides active for #{selected.join(", ")}"
      end

      def url_for(role)
        ENV["#{role.upcase}_DATABASE_URL"] || (ENV["DATABASE_URL"] if role == "primary")
      end

      def require_isolation!
        raise Error, "Database management is disabled with database URL overrides" if current
      end

      # Setup can run callbacks and custom commands before booting the app,
      # and can prepare both environments. Only connection details are safe here.
      def check_management!(environment)
        environment.each_pair do |key, url|
          next unless key.match?(/\A(?:[A-Z0-9_]+_)?DATABASE_URL\z/)
          config = resolve(url)
          if config.database || config.configuration_hash.key?(:database_tasks) || config.configuration_hash.key?(:replica)
            raise Error, "Use connection details only in #{key} for worktree database management."
          end
        end
      end

      def resolve(url)
        require "active_record"
        require "active_record/database_configurations"
        ActiveRecord::DatabaseConfigurations::UrlConfig.new("development", "primary", url)
      rescue URI::Error, ArgumentError, RuntimeError
        raise Error, "Invalid database URL. Check the connection settings.", cause: nil
      end

      private
        # Rails consumes the command name before loading the application.
        # Require an executing Rails command, not just a loaded command class
        # or a matching argument to some other command.
        def native_roles(database)
          root = Gem.loaded_specs["railties"]&.full_gem_path
          return [] unless root

          commands = "#{File.realpath(root)}/lib/rails/commands"
          frames = caller_locations
          paths = frames.filter_map { |frame| frame.absolute_path if frame.base_label == "perform" }
          if COMMANDS.any? { |name| paths.include?("#{commands}/#{name}/#{name}_command.rb") }
            return database.url_overrides
          end
          return [] unless Rails.env.development? && database.server_url_overrides.any?

          return database.server_url_overrides if paths.include?("#{commands}/server/server_command.rb") || rack_boot?(frames)
          []
        rescue SystemCallError
          []
        end

        # Rack launchers can evaluate config.ru with a relative filename and
        # no absolute_path. Match only the application's own rackup file.
        def rack_boot?(frames)
          rackup = Rails.root.join("config.ru")
          rackup.file? && frames.any? do |frame|
            path = frame.absolute_path || frame.path
            path && File.basename(path) == "config.ru" && File.absolute_path(path) == rackup.to_s
          end
        end
    end

    def initialize(roles)
      @urls = roles.to_h do |role|
        url = self.class.url_for(role)
        raise Error, "Supply a database URL for #{role}" if url.to_s.strip.empty?
        [ role, url ]
      end
      keys = roles.map { |role| "#{role.upcase}_DATABASE_URL" }
      keys << "DATABASE_URL" if roles.include?("primary")
      clear_bundler_urls!(keys)
      keys.each { |key| ENV.delete(key) }
    end

    def apply!(expected, env)
      @urls.each do |role, url|
        target = expected.fetch([ env, role ]) { raise Error, "No database configured for #{env}.#{role}" }
        if target.key?("url") || !%w[postgresql mysql2 trilogy].include?(target["adapter"])
          raise Error, "Use an explicit server adapter and database without url: for #{env}.#{role}"
        end
        config = self.class.resolve(url)
        unless config.adapter == target["adapter"]
          raise Error, "Worktree database URL must use the configured adapter for #{env}.#{role}"
        end
        if config.adapter == "postgresql" && config.database && config.database.bytesize > 63
          raise Error, "Database name for #{env}.#{role} exceeds 63 bytes."
        end
        # Trilogy discards the host if a socket is also present.
        target.delete("socket") if config.adapter == "trilogy" && config.host
        target["database"] = config.database if config.database
        target["url"] = url
        target["database_tasks"] = false
      end
    end

    private
      # Bundler restores a copy of its startup environment for original and
      # unbundled subprocesses. Deleting from ENV alone leaves those URLs live.
      def clear_bundler_urls!(keys)
        return unless defined?(Bundler) && Bundler.respond_to?(:original_env)

        snapshot = Bundler::ORIGINAL_ENV if defined?(Bundler::ORIGINAL_ENV)
        if snapshot.is_a?(Hash) && !snapshot.frozen?
          keys.each { |key| snapshot.delete(key) }
        end
        if (Bundler.original_env.keys & keys).any?
          raise Error, "Cannot clear database URLs from Bundler's original environment"
        end
      end
  end
  private_constant :DatabaseUrls
end
