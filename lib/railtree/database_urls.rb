module Railtree
  # Only the launcher can authorize a different target. Keep the URLs in this
  # process, out of the environment inherited by other Rails commands.
  class DatabaseUrls
    USAGE = "Usage: bin/worktree with-database-urls [--roles=primary,queue] console|runner [arguments]"

    class << self
      attr_reader :current

      def run(arguments)
        roles = arguments.first&.start_with?("--roles=") ? arguments.shift.delete_prefix("--roles=") : "primary"
        unless roles.match?(/\A[a-z0-9_]+(?:,[a-z0-9_]+)*\z/) && %w[console runner].include?(arguments.first)
          raise Error, USAGE
        end
        raise Error, "Cannot override database URLs during setup" if ENV.key?("RAILTREE_SETUP")

        @current = new(roles.split(",").uniq)
        # Install the guard even if the application skips Bundler.require.
        require "rails"
        require_relative "railtie"
        ARGV.replace(arguments)
        load File.expand_path("bin/rails")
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
    end

    def initialize(roles)
      @urls = roles.to_h do |role|
        key = "#{role.upcase}_DATABASE_URL"
        url = ENV.delete(key)
        if role == "primary"
          fallback = ENV.delete("DATABASE_URL")
          url ||= fallback
        end
        raise Error, "Supply a database URL for #{role}" if url.to_s.strip.empty?
        [role, url]
      end
    end

    def apply!(expected, env)
      @urls.each do |role, url|
        target = expected.fetch([env, role]) { raise Error, "No database configured for #{env}.#{role}" }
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
  end
  private_constant :DatabaseUrls
end
