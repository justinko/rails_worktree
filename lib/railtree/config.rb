require "yaml"
require "pathname"

module Railtree
  # Settings shared by the bin scripts and the Railtie. Plain YAML so setup can read it before
  # Bundler has loaded Rails.
  class Config
    FILE = "config/worktree.yml"
    MASTER_KEY = "config/master.key"

    STRATEGIES = %w[fresh clone seeded].freeze
    CLONE_ON_BUSY = %w[fail dump].freeze

    attr_reader :database_strategy, :clone_roles, :clone_on_busy, :seed_dependencies, :template_max_age
    attr_reader :root, :name, :databases, :link_files, :notes, :external_databases, :setup_command, :server_command

    def self.load(root, strategy: nil)
      path = File.join(root, FILE)
      raise Error, "Missing #{FILE}. Run bin/rails generate railtree:install." unless File.file?(path)

      settings = YAML.safe_load_file(path) || {}
      config = new(root, settings)
      return config unless strategy && strategy != config.database_strategy

      # Options only apply to the strategy they were declared with.
      settings = settings.except("clone_roles", "clone_on_busy", "seed_dependencies", "template_max_age")
      new(root, settings.merge("database_strategy" => strategy))
    end

    def initialize(root, settings = {})
      @root = root
      @name = settings.fetch("name") { raise Error, "#{FILE} must define name" }.to_s
      raise Error, "#{FILE} name must contain only lowercase letters, digits, and underscores" unless @name.match?(/\A[a-z][a-z0-9_]*\z/)

      @databases = Array(settings.fetch("databases", []))
      @external_databases = Array(settings.fetch("external_databases", []))
      raise Error, "Cannot list external databases in databases" if (@databases & @external_databases).any?
      @database = settings.fetch("database", true)
      @portless = settings.fetch("portless", false)
      @setup_command = settings["setup_command"]
      @server_command = settings["server_command"]
      [ @setup_command, @server_command ].compact.each do |command|
        unless command.is_a?(Array) && command.any? && command.all?(String)
          raise Error, "Use an array of command arguments for setup_command and server_command."
        end
      end
      @link_files = Array(settings.fetch("link_files", [ MASTER_KEY ]))
      @require_master_key = settings.fetch("require_master_key", false)
      @seed = settings.fetch("seed", false)
      @prune = settings["prune"] == true
      raise Error, "Pruning requires Railtree database isolation" if @prune && !@database
      configure_strategy(settings)
      configure_template(settings)
      @notes = Array(settings.fetch("notes", []))
    end

    # Portless hostnames cannot contain underscores.
    def service_name(worktree)
      worktree.service_name(name.tr("_", "-"))
    end

    def require_master_key? = @require_master_key
    def seed? = @seed
    def prune? = @prune
    def copy? = !clone_roles.empty?
    def database? = @database
    def portless? = @portless

    def port(worktree)
      default = worktree.linked? ? 10_000 + GitWorktree.identity_for(worktree.app_root)[-8, 8].to_i(16) % 20_000 : 3000
      port = Integer(ENV.fetch("PORT", default).to_s, 10, exception: false)
      raise Error, "PORT must be between 1 and 65535" unless (1..65535).cover?(port)
      port
    end

    def url(worktree)
      portless? ? Portless.url(service_name(worktree)) : "http://localhost:#{port(worktree)}"
    end

    # Database name for an environment and role, isolated by worktree identity when given one.
    def database(environment, role = nil, identity: nil)
      [ name, identity, environment, (role.to_s unless role.nil? || role.to_s == "primary") ].compact.join("_")
    end

    private
      def configure_strategy(settings)
        if settings.key?("clone_databases")
          raise Error, "Replace clone_databases with database_strategy: clone and clone_roles in #{FILE}."
        end
        @database_strategy = settings.fetch("database_strategy", "fresh")
        raise Error, "Choose database_strategy: fresh, clone or seeded" unless STRATEGIES.include?(database_strategy)
        @clone_roles = settings.fetch("clone_roles", ["primary"])
        if settings.key?("clone_roles") && database_strategy != "clone"
          raise Error, "clone_roles requires database_strategy: clone"
        end
        if settings.key?("clone_on_busy") && database_strategy != "clone"
          raise Error, "clone_on_busy requires database_strategy: clone"
        end
        @clone_on_busy = settings.fetch("clone_on_busy", "fail")
        unless CLONE_ON_BUSY.include?(clone_on_busy)
          raise Error, "Choose clone_on_busy: fail or dump"
        end
        unless clone_roles.is_a?(Array) && clone_roles.any? && clone_roles.all? { |role| role.is_a?(String) && role.match?(/\A[a-z0-9_]+\z/) }
          raise Error, "Use a list of development roles for clone_roles, e.g. [primary]."
        end
        @clone_roles = [] if database_strategy == "fresh"
        if clone_roles.any?
          raise Error, "Cloning requires Railtree database isolation" unless database?
          raise Error, "Cannot combine database copying with setup_command" if setup_command
          raise Error, "Cannot clone external databases" if (clone_roles & external_databases).any?
          if prune? && (clone_roles - ["primary"] - databases).any?
            raise Error, "List additional cloned roles in databases when pruning is enabled"
          end
        end
      end

      def configure_template(settings)
        if database_strategy != "seeded" && (settings.key?("seed_dependencies") || settings.key?("template_max_age"))
          raise Error, "seed_dependencies and template_max_age require database_strategy: seeded"
        end
        @seed_dependencies = settings.fetch("seed_dependencies", [])
        unless seed_dependencies.is_a?(Array) && seed_dependencies.all? { |path| valid_input?(path) }
          raise Error, "List seed_dependencies as file or directory paths"
        end
        @template_max_age = settings["template_max_age"]
        if !template_max_age.nil? && !/\A[1-9]\d*[smhd]\z/.match?(template_max_age.to_s)
          raise Error, "Use a positive template_max_age such as 12h or 7d"
        end
      end

      def valid_input?(path)
        path.is_a?(String) && !path.empty? && Pathname(path).relative? &&
          (Pathname(path).each_filename.to_a & %w[. .. .git]).empty?
      end
  end
end
