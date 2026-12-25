require "digest"
require "pathname"
require "yaml"

module Railtree
  # Settings shared by bin/worktree and the Railtie. Plain YAML so setup and
  # launchers can read it before Bundler has loaded Rails.
  class Config
    FILE = "config/railtree.yml"
    LEGACY_FILE = "config/worktree.yml"
    MASTER_KEY = "config/master.key"

    STRATEGIES = %w[fresh clone seeded].freeze
    CLONE_ON_BUSY = %w[fail dump].freeze

    TOP_LEVEL_KEYS = %w[name server setup database isolation].freeze
    ISOLATION_DEFAULTS = { "cache" => true, "action_cable" => true, "active_job" => true }.freeze
    SERVER_KEYS = %w[portless port_range command hostname services].freeze
    SETUP_KEYS = %w[command link_files require_master_key seed notes provision].freeze
    DATABASE_KEYS = %w[strategy prune external url_overrides clone seeded].freeze
    CLONE_KEYS = %w[roles on_busy copy_uploads].freeze
    SEEDED_KEYS = %w[seed_file dependencies max_age cache_size].freeze

    DEFAULT_PORT_RANGE = [ 10_000, 29_999 ].freeze
    DEFAULT_CACHE_SIZE = 3
    MAX_CACHE_SIZE = 10

    attr_reader :isolation
    attr_reader :root, :name, :port_range, :server_command, :hostname, :services
    attr_reader :setup_command, :link_files, :notes
    attr_reader :database_strategy, :external_databases, :url_overrides
    attr_reader :clone_roles, :clone_on_busy
    attr_reader :seed_dependencies, :template_max_age, :template_cache_size

    def self.configured?(root)
      return true if File.file?(File.join(root, FILE))
      if File.file?(File.join(root, LEGACY_FILE))
        raise Error, "Migrate #{LEGACY_FILE} to the nested settings in #{FILE} before using Railtree."
      end
      false
    end

    def self.load(root, strategy: nil)
      raise Error, "Missing #{FILE}. Run bin/rails generate railtree:install." unless configured?(root)

      settings = YAML.safe_load_file(File.join(root, FILE))
      settings = {} if settings.nil?
      config = new(root, settings)
      return config unless strategy && strategy != config.database_strategy

      raise Error, "Database strategies require Railtree database isolation" unless config.database?
      database = (settings["database"].is_a?(Hash) ? settings["database"].dup : {})
      database.delete("clone")
      database.delete("seeded")
      database["strategy"] = strategy
      new(root, settings.merge("database" => database))
    end

    def initialize(root, settings = {})
      check_keys!(settings, TOP_LEVEL_KEYS, "top-level")
      @root = root
      @name = settings.fetch("name") { raise Error, "#{FILE} must define name" }.to_s
      unless @name.match?(/\A[a-z][a-z0-9_]*\z/)
        raise Error, "Start the app name with a lowercase letter and use only lowercase letters, digits and underscores"
      end

      overrides = settings.fetch("isolation", {})
      check_keys!(overrides, ISOLATION_DEFAULTS.keys, "isolation")
      overrides.each { |key, value| validate_boolean!(value, "isolation.#{key}") }
      @isolation = ISOLATION_DEFAULTS.merge(overrides).freeze

      configure_server(settings["server"])
      configure_setup(settings["setup"])
      configure_database(settings["database"])
    end

    # Portless hostnames cannot contain underscores.
    def service_name(worktree)
      worktree.service_name(name.tr("_", "-"))
    end

    def portless? = @portless
    def require_master_key? = @require_master_key
    def provision? = @provision
    def seed? = @seed
    def database? = @database
    def prune? = @prune
    def copy? = !clone_roles.empty?
    def copy_uploads? = database_strategy == "clone" && clone_roles.include?("primary") && @copy_uploads

    def template_seed_file
      @template_seed_file || (seed? ? "db/railtree_seeds.rb" : "db/seeds.rb")
    end

    def custom_template_seed_file?
      template_seed_file != "db/seeds.rb"
    end

    def port(worktree, service: nil)
      min, max = port_range
      span = max - min + 1
      if service
        env_key = "#{service.to_s.upcase.tr("-", "_")}_PORT"
        default = min + Digest::SHA256.hexdigest("#{worktree.app_root}\0#{service}")[0, 8].to_i(16) % span
        primary = port(worktree)
        default = min + ((default - min + 1) % span) if default == primary && span > 1
        raw = ENV.fetch(env_key, default).to_s
        value = Integer(raw, 10, exception: false)
        raise Error, "#{env_key} must be between 1 and 65535" unless (1..65535).cover?(value)
        return value
      end

      default = worktree.linked? ? min + GitWorktree.identity_for(worktree.app_root)[-8, 8].to_i(16) % span : 3000
      value = Integer(ENV.fetch("PORT", default).to_s, 10, exception: false)
      raise Error, "PORT must be between 1 and 65535" unless (1..65535).cover?(value)
      value
    end

    def url(worktree)
      return Portless.url(service_name(worktree)) if portless?

      host = hostname == "worktree" && worktree.linked? ? "#{service_name(worktree)}.localhost" : "localhost"
      "http://#{host}:#{port(worktree)}"
    end

    def service_ports(worktree)
      services.to_h { |service| [service, port(worktree, service:)] }
    end

    # Database name for an environment and role, isolated by worktree identity when given one.
    def database(environment, role = nil, identity: nil)
      [ name, identity, environment, (role.to_s unless role.nil? || role.to_s == "primary") ].compact.join("_")
    end

    private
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

      def configure_server(raw)
        server = raw.nil? ? {} : raw
        check_keys!(server, SERVER_KEYS, "server")
        @portless = validate_boolean!(server.fetch("portless", false), "server.portless")
        @hostname = server.fetch("hostname", "worktree")
        unless %w[localhost worktree].include?(hostname)
          raise Error, "server.hostname must be localhost or worktree"
        end
        if hostname == "worktree" && (name.length > 63 || name.end_with?("_"))
          raise Error, "Worktree hostnames require an app name of at most 63 characters without a trailing underscore"
        end
        @services = server.fetch("services", [])
        unless services.is_a?(Array) && services.all? { |service| service.is_a?(String) && service.match?(/\A[a-z][a-z0-9_-]*\z/) } &&
            services.map { |service| service.tr("-", "_") }.uniq.size == services.size
          raise Error, "server.services must list distinct lowercase service names"
        end
        @server_command = server["command"]
        validate_command!(@server_command, "server.command")

        range = server.fetch("port_range", DEFAULT_PORT_RANGE)
        unless range.is_a?(Array) && range.size == 2 && range.all?(Integer) &&
            (1024..65535).cover?(range[0]) && (1024..65535).cover?(range[1]) && range[0] <= range[1]
          raise Error, "server.port_range must be [min, max] integers between 1024 and 65535"
        end
        @port_range = range.freeze
      end

      def configure_setup(raw)
        setup = raw.nil? ? {} : raw
        check_keys!(setup, SETUP_KEYS, "setup")
        @setup_command = setup["command"]
        validate_command!(@setup_command, "setup.command")
        @link_files = Array(setup.fetch("link_files", [ MASTER_KEY ]))
        unless @link_files.all?(String)
          raise Error, "setup.link_files must be a list of relative file paths"
        end
        @require_master_key = validate_boolean!(setup.fetch("require_master_key", false), "setup.require_master_key")
        @provision = validate_boolean!(setup.fetch("provision", false), "setup.provision")
        @seed = validate_boolean!(setup.fetch("seed", false), "setup.seed")
        @notes = Array(setup.fetch("notes", []))
        unless @notes.all?(String)
          raise Error, "setup.notes must be a list of strings"
        end
      end

      def configure_database(raw)
        if raw == false
          @database = false
          @prune = false
          @external_databases = []
          @url_overrides = []
          @database_strategy = "fresh"
          @clone_roles = []
          @clone_on_busy = "fail"
          @template_seed_file = nil
          @seed_dependencies = []
          @template_max_age = nil
          @template_cache_size = DEFAULT_CACHE_SIZE
          return
        end

        @database = true
        db = (raw.nil? || raw == true) ? {} : raw
        check_keys!(db, DATABASE_KEYS, "database")

        @prune = validate_boolean!(db.fetch("prune", false), "database.prune")
        @external_databases = database_roles(db, "external")
        @url_overrides = database_roles(db, "url_overrides").uniq

        @database_strategy = db.fetch("strategy", "fresh")
        raise Error, "Choose database.strategy: fresh, clone or seeded" unless STRATEGIES.include?(database_strategy)

        configure_clone(db["clone"])
        configure_seeded(db["seeded"])

        if copy?
          raise Error, "Cannot combine database copying with setup.command" if setup_command
          raise Error, "Cannot clone external databases" if (clone_roles & external_databases).any?
        end
      end

      def database_roles(db, key)
        roles = db.fetch(key, [])
        unless roles.is_a?(Array) && roles.all? { |role| role.is_a?(String) && role.match?(/\A[a-z0-9_]+\z/) }
          raise Error, "Use a list of role names for database.#{key}, e.g. [legacy]."
        end
        roles
      end

      def configure_clone(raw)
        if !raw.nil? && database_strategy != "clone"
          raise Error, "database.clone requires database.strategy: clone"
        end
        clone = raw.nil? ? {} : raw
        check_keys!(clone, CLONE_KEYS, "database.clone")
        @copy_uploads = validate_boolean!(clone.fetch("copy_uploads", true), "database.clone.copy_uploads")

        @clone_on_busy = clone.fetch("on_busy", "fail")
        unless CLONE_ON_BUSY.include?(@clone_on_busy)
          raise Error, "Choose database.clone.on_busy: fail or dump"
        end

        roles = clone.fetch("roles", [ "primary" ])
        unless roles.is_a?(Array) && roles.any? && roles.all? { |role| role.is_a?(String) && role.match?(/\A[a-z0-9_]+\z/) }
          raise Error, "Use a list of development roles for database.clone.roles, e.g. [primary]."
        end
        @clone_roles = database_strategy == "fresh" ? [] : roles
      end

      def configure_seeded(raw)
        if !raw.nil? && database_strategy != "seeded"
          raise Error, "database.seeded requires database.strategy: seeded"
        end
        seeded = raw.nil? ? {} : raw
        check_keys!(seeded, SEEDED_KEYS, "database.seeded")

        @template_seed_file = seeded["seed_file"]
        if !@template_seed_file.nil? && !valid_input?(@template_seed_file)
          raise Error, "database.seeded.seed_file must be an app-relative file path"
        end

        @seed_dependencies = seeded.fetch("dependencies", [])
        unless @seed_dependencies.is_a?(Array) && @seed_dependencies.all? { |path| valid_input?(path) }
          raise Error, "List database.seeded.dependencies as app-relative file or directory paths"
        end

        @template_max_age = seeded["max_age"]
        if !@template_max_age.nil? && !/\A[1-9]\d*[smhd]\z/.match?(@template_max_age.to_s)
          raise Error, "Use a positive database.seeded.max_age such as 12h or 7d"
        end

        @template_cache_size = seeded.fetch("cache_size", DEFAULT_CACHE_SIZE)
        unless @template_cache_size.is_a?(Integer) && (1..MAX_CACHE_SIZE).cover?(@template_cache_size)
          raise Error, "database.seeded.cache_size must be an integer between 1 and #{MAX_CACHE_SIZE}"
        end
      end

      def valid_input?(path)
        path.is_a?(String) && !path.empty? && Pathname(path).relative? &&
          (Pathname(path).each_filename.to_a & %w[. .. .git]).empty?
      end
  end
end
