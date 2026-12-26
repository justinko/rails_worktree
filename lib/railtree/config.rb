require "digest"
require "pathname"
require "yaml"

module Railtree
  # Settings shared by bin/worktree and the Railtie. Plain YAML so setup and
  # launchers can read it before Bundler has loaded Rails.
  class Config
    FILE = "config/railtree.yml"
    MASTER_KEY = "config/master.key"

    STRATEGIES = %w[fresh clone seeded].freeze
    CLONE_ON_BUSY = %w[fail dump].freeze

    TOP_LEVEL_KEYS = %w[name server setup database isolation].freeze
    ISOLATION_DEFAULTS = { "cache" => true, "action_cable" => true, "active_job" => true }.freeze
    SERVER_KEYS = %w[portless service_name port_range command hostname services].freeze
    SETUP_KEYS = %w[command link_files require_master_key seed notes provision].freeze
    DATABASE_KEYS = %w[strategy prune external url_overrides server_url_overrides clone seeded].freeze
    CLONE_KEYS = %w[roles on_busy copy_uploads].freeze
    SEEDED_KEYS = %w[seed_file dependencies max_age cache_size].freeze

    DEFAULT_PORT_RANGE = [ 10_000, 29_999 ].freeze
    DEFAULT_CACHE_SIZE = 3
    MAX_CACHE_SIZE = 10
    DURATION_UNITS = { "s" => 1, "m" => 60, "h" => 3600, "d" => 86_400 }.freeze

    Server = Data.define(:hostname, :portless, :service_name, :port_range, :command, :services) do
      def self.port_env_key(service)
        "#{service.to_s.upcase.tr("-", "_")}_PORT"
      end

      def portless? = portless
      def worktree_hostname? = hostname == "worktree"
    end

    Isolation = Data.define(:cache, :action_cable, :active_job) do
      def cache? = cache
      def action_cable? = action_cable
      def active_job? = active_job
    end

    Setup = Data.define(:command, :link_files, :require_master_key, :provision, :seed, :notes) do
      def require_master_key? = require_master_key
      def provision? = provision
      def seed? = seed
    end

    Clone = Data.define(:roles, :on_busy, :copy_uploads) do
      def copy_uploads? = copy_uploads
      def copy_primary_uploads? = roles.include?("primary") && copy_uploads
      def fail_on_busy? = on_busy == "fail"
      def dump_on_busy? = on_busy == "dump"
    end

    Seeded = Data.define(:seed_file, :custom_seed_file, :dependencies, :max_age, :cache_size) do
      def custom_seed_file? = custom_seed_file

      def max_age_seconds
        return nil unless max_age
        max_age.to_i * DURATION_UNITS.fetch(max_age[-1])
      end
    end

    Database = Data.define(:enabled, :strategy, :prune, :external, :url_overrides, :server_url_overrides, :clone, :seeded) do
      def enabled? = enabled
      def fresh? = enabled && strategy == "fresh"
      def clone? = enabled && strategy == "clone"
      def seeded? = enabled && strategy == "seeded"
      def copy? = clone? || seeded?
      def prune? = enabled && prune

      def external_role?(db)
        external.include?(db.name) && !db.database_tasks? && !db.replica?
      end

      def managed_source_roles
        if clone?
          clone.roles
        elsif seeded?
          [ "primary" ]
        else
          []
        end
      end
    end

    attr_reader :name, :server, :isolation, :setup, :database

    def self.configured?(root)
      File.file?(File.join(root, FILE))
    end

    def self.load(root, strategy: nil)
      raise Error, "Missing #{FILE}. Run bin/rails generate railtree:install." unless configured?(root)

      settings = YAML.safe_load_file(File.join(root, FILE))
      settings = {} if settings.nil?
      config = new(settings)
      return config unless strategy && strategy != config.database.strategy

      raise Error, "Database strategies require Railtree database isolation" unless config.database.enabled?
      db = settings["database"].is_a?(Hash) ? settings["database"].dup : {}
      db.delete("clone")
      db.delete("seeded")
      db["strategy"] = strategy
      new(settings.merge("database" => db))
    end

    def initialize(settings = {})
      check_keys!(settings, TOP_LEVEL_KEYS, "top-level")
      @name = settings.fetch("name") { raise Error, "#{FILE} must define name" }.to_s
      unless @name.match?(/\A[a-z][a-z0-9_]*\z/)
        raise Error, "Start the app name with a lowercase letter and use only lowercase letters, digits and underscores"
      end

      @isolation = build_isolation(settings["isolation"])
      @server = build_server(settings["server"])
      @setup = build_setup(settings["setup"])
      @database = build_database(settings["database"])
    end

    def service_name(worktree)
      worktree.service_name(server.service_name || name.tr("_", "-"))
    end

    def port(worktree, service: nil, environment: ENV)
      min, max = server.port_range
      span = max - min + 1
      if service
        env_key = Server.port_env_key(service)
        default = min + Digest::SHA256.hexdigest("#{worktree.app_root}\0#{service}")[0, 8].to_i(16) % span
        primary = port(worktree, environment:)
        default = min + ((default - min + 1) % span) if default == primary && span > 1
        return parse_port!(environment[env_key], default, env_key)
      end

      default = worktree.linked? ? min + Digest::SHA256.hexdigest(worktree.app_root)[0, 8].to_i(16) % span : 3000
      parse_port!(environment["PORT"], default, "PORT")
    end

    def url(worktree, environment: ENV)
      return Portless.url(service_name(worktree), environment:) if server.portless?

      host = server.worktree_hostname? && worktree.linked? ? "#{service_name(worktree)}.localhost" : "localhost"
      "http://#{host}:#{port(worktree, environment:)}"
    end

    def service_ports(worktree, environment: ENV)
      server.services.to_h { |service| [ service, port(worktree, service:, environment:) ] }
    end

    # Database name for an environment and role, isolated by worktree identity when given one.
    def database_name(environment, role = nil, identity: nil)
      [ name, identity, environment, (role.to_s unless role.nil? || role.to_s == "primary") ].compact.join("_")
    end

    private
      def parse_port!(raw, default, env_key)
        value = Integer((raw.nil? ? default : raw).to_s, 10, exception: false)
        raise Error, "#{env_key} must be between 1 and 65535" unless (1..65535).cover?(value)
        value
      end

      def check_keys!(hash, allowed, context)
        raise Error, "#{context} must be a mapping in #{FILE}" unless hash.is_a?(Hash)
        unknown = hash.keys.map(&:to_s) - allowed
        raise Error, "Unknown #{context} option(s) in #{FILE}: #{unknown.join(", ")}" if unknown.any?
      end

      def validate_command!(command, key)
        return if command.nil?
        unless command.is_a?(Array) && command.any? && command.all?(String)
          raise Error, "Use an array of command arguments for #{key}."
        end
      end

      def validate_boolean!(value, key)
        unless value == true || value == false
          raise Error, "#{key} must be true or false in #{FILE}"
        end
        value
      end

      def build_isolation(raw)
        overrides = raw.nil? ? {} : raw
        check_keys!(overrides, ISOLATION_DEFAULTS.keys, "isolation")
        overrides.each { |key, value| validate_boolean!(value, "isolation.#{key}") }
        merged = ISOLATION_DEFAULTS.merge(overrides)
        Isolation.new(
          cache: merged.fetch("cache"),
          action_cable: merged.fetch("action_cable"),
          active_job: merged.fetch("active_job")
        )
      end

      def build_server(raw)
        settings = raw.nil? ? {} : raw
        check_keys!(settings, SERVER_KEYS, "server")
        portless = validate_boolean!(settings.fetch("portless", false), "server.portless")
        hostname = settings.fetch("hostname", "worktree")
        unless %w[localhost worktree].include?(hostname)
          raise Error, "server.hostname must be localhost or worktree"
        end
        if settings.key?("service_name")
          raise Error, "server.service_name requires server.portless: true" unless portless
          service_name = Portless.normalize_service_name(settings["service_name"])
        elsif hostname == "worktree" && (name.length > 63 || name.end_with?("_"))
          raise Error, "Worktree hostnames require an app name of at most 63 characters without a trailing underscore"
        end

        services = settings.fetch("services", [])
        unless services.is_a?(Array) && services.all? { |service| service.is_a?(String) && service.match?(/\A[a-z][a-z0-9_-]*\z/) } &&
            services.map { |service| service.tr("-", "_") }.uniq.size == services.size
          raise Error, "server.services must list distinct lowercase service names"
        end

        command = settings["command"]
        validate_command!(command, "server.command")

        range = settings.fetch("port_range", DEFAULT_PORT_RANGE)
        unless range.is_a?(Array) && range.size == 2 && range.all?(Integer) &&
            (1024..65535).cover?(range[0]) && (1024..65535).cover?(range[1]) && range[0] <= range[1]
          raise Error, "server.port_range must be [min, max] integers between 1024 and 65535"
        end

        Server.new(
          hostname:,
          portless:,
          service_name:,
          port_range: range.freeze,
          command: command&.dup&.freeze,
          services: services.dup.freeze
        )
      end

      def build_setup(raw)
        settings = raw.nil? ? {} : raw
        check_keys!(settings, SETUP_KEYS, "setup")
        command = settings["command"]
        validate_command!(command, "setup.command")

        link_files = settings.fetch("link_files", [ MASTER_KEY ])
        unless link_files.is_a?(Array) && link_files.all?(String)
          raise Error, "setup.link_files must be a list of relative file paths"
        end

        require_master_key = validate_boolean!(settings.fetch("require_master_key", false), "setup.require_master_key")
        provision = validate_boolean!(settings.fetch("provision", false), "setup.provision")
        seed = validate_boolean!(settings.fetch("seed", false), "setup.seed")

        notes = settings.fetch("notes", [])
        unless notes.is_a?(Array) && notes.all?(String)
          raise Error, "setup.notes must be a list of strings"
        end

        Setup.new(
          command: command&.dup&.freeze,
          link_files: link_files.dup.freeze,
          require_master_key:,
          provision:,
          seed:,
          notes: notes.dup.freeze
        )
      end

      def build_database(raw)
        if raw == false
          return Database.new(
            enabled: false,
            strategy: "fresh",
            prune: false,
            external: [].freeze,
            url_overrides: [].freeze,
            server_url_overrides: [].freeze,
            clone: nil,
            seeded: nil
          )
        end

        db = (raw.nil? || raw == true) ? {} : raw
        check_keys!(db, DATABASE_KEYS, "database")

        prune = validate_boolean!(db.fetch("prune", false), "database.prune")
        external = database_roles(db, "external").freeze
        url_overrides = database_roles(db, "url_overrides").uniq.freeze
        server_url_overrides = database_roles(db, "server_url_overrides").uniq.freeze

        strategy = db.fetch("strategy", "fresh")
        raise Error, "Choose database.strategy: fresh, clone or seeded" unless STRATEGIES.include?(strategy)

        clone = build_clone(db["clone"], strategy)
        seeded = build_seeded(db["seeded"], strategy)

        database = Database.new(
          enabled: true,
          strategy:,
          prune:,
          external:,
          url_overrides:,
          server_url_overrides:,
          clone:,
          seeded:
        )

        if database.copy?
          raise Error, "Cannot combine database copying with setup.command" if setup.command
          raise Error, "Cannot clone external databases" if (database.managed_source_roles & external).any?
        end

        database
      end

      def database_roles(hash, key, default: [], allow_empty: true, message: "Use a list of role names for database.#{key}, e.g. [legacy].")
        roles = hash.fetch(key, default)
        unless roles.is_a?(Array) && (allow_empty || roles.any?) && roles.all? { |role| role.is_a?(String) && role.match?(/\A[a-z0-9_]+\z/) }
          raise Error, message
        end
        roles
      end

      def build_clone(raw, strategy)
        if !raw.nil? && strategy != "clone"
          raise Error, "database.clone requires database.strategy: clone"
        end
        return nil unless strategy == "clone"

        clone = raw.nil? ? {} : raw
        check_keys!(clone, CLONE_KEYS, "database.clone")
        copy_uploads = validate_boolean!(clone.fetch("copy_uploads", true), "database.clone.copy_uploads")

        on_busy = clone.fetch("on_busy", "fail")
        unless CLONE_ON_BUSY.include?(on_busy)
          raise Error, "Choose database.clone.on_busy: fail or dump"
        end

        roles = database_roles(clone, "roles", default: [ "primary" ], allow_empty: false,
          message: "Use a list of development roles for database.clone.roles, e.g. [primary].")

        Clone.new(roles: roles.dup.freeze, on_busy:, copy_uploads:)
      end

      def build_seeded(raw, strategy)
        if !raw.nil? && strategy != "seeded"
          raise Error, "database.seeded requires database.strategy: seeded"
        end
        return nil unless strategy == "seeded"

        seeded = raw.nil? ? {} : raw
        check_keys!(seeded, SEEDED_KEYS, "database.seeded")

        configured_seed_file = seeded["seed_file"]
        if !configured_seed_file.nil? && !valid_input?(configured_seed_file)
          raise Error, "database.seeded.seed_file must be an app-relative file path"
        end
        seed_file = configured_seed_file || (setup.seed? ? "db/railtree_seeds.rb" : "db/seeds.rb")

        dependencies = seeded.fetch("dependencies", [])
        unless dependencies.is_a?(Array) && dependencies.all? { |path| valid_input?(path) }
          raise Error, "List database.seeded.dependencies as app-relative file or directory paths"
        end

        max_age = seeded["max_age"]
        if !max_age.nil? && !/\A[1-9]\d*[smhd]\z/.match?(max_age.to_s)
          raise Error, "Use a positive database.seeded.max_age such as 12h or 7d"
        end

        cache_size = seeded.fetch("cache_size", DEFAULT_CACHE_SIZE)
        unless cache_size.is_a?(Integer) && (1..MAX_CACHE_SIZE).cover?(cache_size)
          raise Error, "database.seeded.cache_size must be an integer between 1 and #{MAX_CACHE_SIZE}"
        end

        Seeded.new(
          seed_file:,
          custom_seed_file: seed_file != "db/seeds.rb",
          dependencies: dependencies.dup.freeze,
          max_age: max_age&.to_s,
          cache_size:
        )
      end

      def valid_input?(path)
        path.is_a?(String) && !path.empty? && Pathname(path).relative? &&
          (Pathname(path).each_filename.to_a & %w[. .. .git]).empty?
      end
  end
end
