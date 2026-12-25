require "fileutils"
require_relative "server"
require_relative "registry"

module Railtree
  # Non-Rails checkout execution context shared by CLI commands and Setup.
  class Workspace
    TEMPLATE_ACTIONS = %w[status refresh remove].freeze

    attr_reader :root, :environment, :stdout, :stderr

    def initialize(root, environment: ENV, stdout: $stdout, stderr: $stderr, strategy: nil)
      @root = File.expand_path(root)
      @environment = environment
      @stdout = stdout
      @stderr = stderr
      @strategy = strategy
    end

    def config
      @config ||= Config.load(root, strategy: @strategy)
    end

    def worktree
      @worktree ||= GitWorktree.new(root)
    end

    def store
      @store ||= StateStore.new(worktree, config)
    end

    def registry
      @registry ||= Registry.new(worktree, config)
    end

    def with_strategy(strategy)
      return self if strategy == @strategy
      self.class.new(root, environment:, stdout:, stderr:, strategy:)
    end

    def up(reset: false, strategy: nil)
      require_relative "setup"
      Setup.new(with_strategy(strategy)).up(reset:, strategy:)
    end

    def setup(reset: false, strategy: nil, agent_hook: false)
      require_relative "setup"
      Setup.new(with_strategy(strategy)).setup(reset:, strategy:, agent_hook:)
    end

    def rails_env
      Env.rails_env(environment)
    end

    def development?
      rails_env == "development"
    end

    def linked_development?
      development? && worktree.linked?
    end

    def marker_path
      store.setup_marker_path
    end

    def info
      in_root do
        id = worktree.identity if worktree.linked?
        {
          "app" => config.name,
          "root" => worktree.root,
          "app_root" => worktree.app_root,
          "linked" => worktree.linked?,
          "identity" => id,
          "service_name" => config.service_name(worktree),
          "port" => (config.server.portless? ? nil : config.port(worktree, environment:)),
          "url" => config.url(worktree, environment:),
          "services" => config.service_ports(worktree, environment:),
          "setup_completed" => (worktree.linked? ? File.exist?(marker_path) : nil),
          "database" => if config.database.enabled?
            {
              "strategy" => config.database.strategy,
              "prune" => config.database.prune?,
              "conventional_estimates" => {
                "development" => config.database_name("development", identity: id),
                "test" => config.database_name("test", identity: id)
              }
            }
          else
            false
          end
        }
      end
    end

    def adopt(identity)
      DatabaseUrls.require_isolation!
      in_root do
        raise Error, "Adoption requires a linked development database" unless linked_development? && config.database.enabled?
        store.with_lock(store.setup_lock_path, "Cannot lock checkout") do
          registry.claim!(adopt: identity)
        end
        stdout.puts "Adopted #{identity}. Run bin/worktree setup."
      end
    end

    def server(arguments = [])
      raise Error, "The server requires development" unless development?
      DatabaseUrls.require_isolation!
      validate_server_arguments!(arguments)
      in_root do
        registry.claim!
        start_server_process(arguments)
      end
    end

    def prune(dry_run: false)
      run_cleanup_command("prune", dry_run:)
    end

    def archive
      run_cleanup_command("archive")
    end

    def template(action)
      DatabaseUrls.require_isolation!
      unless TEMPLATE_ACTIONS.include?(action)
        raise Error, "Usage: bin/worktree template status|refresh|remove"
      end

      in_root do
        raise Error, "Template commands require a linked development checkout" unless linked_development?
        raise Error, "Template commands require managed setup" if config.setup.command || !config.database.enabled?
        raise Error, "Template commands require database.strategy: seeded" unless config.database.seeded?

        DatabaseUrls.check_management!(environment)
        link_files
        run_command(copy_environment, "bin/rails", "railtree:template:#{action}", out: :out)
      end
    end

    def exec(arguments, roles: "primary")
      DatabaseUrls.require_isolation!
      in_root do
        unless ISOLATED_ENVIRONMENTS.include?(rails_env) && worktree.linked? && config.database.enabled?
          raise Error, "Database URL overrides require isolation in a linked development or test checkout"
        end
        DatabaseUrls.run(arguments, roles:)
      end
    end

    def in_root(&block)
      Dir.chdir(root, &block)
    end

    def start_server_process(arguments = [])
      command = config.server.command
      command ||= File.executable?("bin/dev") ? [ "bin/dev" ] : [ "bin/rails", "server" ]
      Server.start(config, worktree, command + arguments, environment:)
    end

    def link_files
      key_from_environment = !environment["RAILS_MASTER_KEY"].to_s.empty?
      config.setup.link_files.each do |file|
        next if file == Config::MASTER_KEY && key_from_environment

        worktree.link_file(file)
      end

      if config.setup.require_master_key? && !key_from_environment && !File.file?(Config::MASTER_KEY)
        raise Error, "Missing credentials key. Restore #{Config::MASTER_KEY} in the main checkout and rerun bin/worktree, " \
          "or set RAILS_MASTER_KEY. Existing worktree keys and symlinks are never overwritten."
      end
    end

    # Even a fresh setup can overlap a one-time copy in the same checkout.
    def with_checkout_lock(action = nil)
      lock_setup = !action && config.database.enabled?
      return yield unless linked_development? && (action == "archive" || lock_setup)

      store.with_lock(store.setup_lock_path, "Cannot lock worktree setup") { yield }
    end

    def copy_environment(reset: false)
      {
        Env::SETUP => worktree.identity,
        Env::DATABASE_STRATEGY => config.database.strategy,
        Env::RESET => (reset ? "1" : nil)
      }
    end

    def run_command(variables, *arguments, out:)
      system(variables.merge(Env::MANAGEMENT => "1"), *arguments, out:) || raise(Error, "#{arguments.join(" ")} failed")
    end

    def run_cleanup(action, dry_run: false, out: nil)
      targets = registry.candidates(action, dry_run:)
      if targets.empty?
        stdout.puts "No orphan worktree databases to prune." if dry_run
        return
      end

      runner = 'require "railtree/postgresql/workflow"; Railtree::PostgreSQL::Workflow.cli_cleanup!(ARGV.fetch(0), dry_run: ARGV[1] == "true")'
      stream = out || (dry_run ? :out : :err)
      variables = { "RAILS_ENV" => "development", Env::MANAGEMENT => "1" }
      variables[Env::RECLAIM] = worktree.identity if action == "prepare" && targets.include?(worktree.root)
      variables[Env::INSPECT] = "1" if dry_run
      success = system(variables, "bin/rails", "runner", runner, action, dry_run.to_s, out: stream)
      if action == "prepare"
        # A failed boot can be tolerated only if this instance owns its registration.
        if registry.candidates(action).include?(worktree.root)
          raise Error, "Previous checkout cleanup failed. Resolve the problem and retry bin/worktree."
        end
        stderr.puts "Orphan cleanup failed. Retry bin/worktree prune." unless success
      elsif !success
        raise Error, "Worktree #{action} failed"
      end
    end

    private
      def validate_server_arguments!(arguments)
        # Launchers can pass options through to Rails. Thor accepts grouped short
        # flags (-de, -dp), attached values (-p4100) and no-/skip- aliases.
        arguments.each do |argument|
          case argument
          when /^--environment(?:=|$)/, /^-e/, /^-[A-Za-z]+e[A-Za-z]*$/
            raise Error, "The server requires development. Omit -e and --environment."
          when /^--(?:(?:no|skip)[-_])?port(?:=|$)/, /^-p/, /^-[A-Za-z]+p[A-Za-z]*$/
            hint = config.server.portless? ? "Portless assigns the port." : "Use PORT=4100 bin/worktree server instead."
            raise Error, "Omit -p and --port. #{hint}"
          end
        end
      end

      def run_cleanup_command(action, dry_run: false)
        DatabaseUrls.require_isolation!
        raise Error, "Worktree cleanup requires development" unless development?

        in_root do
          raise Error, "Only a linked worktree can be archived" if action == "archive" && !worktree.linked?

          DatabaseUrls.check_management!(environment)
          with_checkout_lock(action) do
            link_files
            run_cleanup(action, dry_run:)
            FileUtils.rm_f(marker_path) if action == "archive" && !dry_run
          end
        end
      end
  end
end
