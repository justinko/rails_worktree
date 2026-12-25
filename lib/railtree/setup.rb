require "fileutils"
require "securerandom"
require_relative "server"
require_relative "registry"

module Railtree
  # Prepares a checkout for development (invoked by Railtree::CLI / bin/worktree).
  # Orca, Codex, and Claude Code run it for new worktrees; it is also safe to rerun by hand.
  class Setup
    TEMPLATE_ACTIONS = %w[status refresh remove].freeze

    attr_reader :root, :config, :worktree, :environment

    def initialize(root, environment: ENV)
      @root = File.expand_path(root)
      @environment = environment
    end

    def up(reset: false, strategy: nil)
      run_setup(reset:, strategy:, start_server: true)
    end

    def setup(reset: false, strategy: nil, agent_hook: false)
      run_setup(reset:, strategy:, agent_hook:, start_server: false)
    end

    def adopt(identity)
      DatabaseUrls.require_isolation!
      @config = Config.load(root)
      @worktree = GitWorktree.new(root)
      raise Error, "Adoption requires a linked development database" unless linked_development? && config.database?
      store.with_lock(store.setup_lock_path, "Cannot lock checkout") do
        Registry.new(worktree, config).claim!(adopt: identity)
      end
      puts "Adopted #{identity}. Run bin/worktree setup."
    end

    def server
      raise Error, "The server requires development" unless development?
      DatabaseUrls.require_isolation!
      Dir.chdir(root) do
        @config = Config.load(root)
        @worktree = GitWorktree.new(root)
        Registry.new(worktree, config).claim!
        start_server_process
      end
    end

    def prune(dry_run: false)
      run_cleanup("prune", dry_run:)
    end

    def archive
      run_cleanup("archive")
    end

    def template(action)
      DatabaseUrls.require_isolation!
      unless TEMPLATE_ACTIONS.include?(action)
        raise Error, "Usage: bin/worktree template status|refresh|remove"
      end

      Dir.chdir(root) do
        @config = Config.load(root)
        @worktree = GitWorktree.new(root)
        raise Error, "Template commands require a linked development checkout" unless linked_development?
        raise Error, "Template commands require managed setup" if config.setup_command || !config.database?
        raise Error, "Template commands require database.strategy: seeded" unless config.database_strategy == "seeded"

        DatabaseUrls.check_management!(environment)
        link_files
        command(copy_environment, "bin/rails", "railtree:template:#{action}", out: :out)
      end
    end

    def exec(arguments, roles: "primary")
      DatabaseUrls.require_isolation!
      Dir.chdir(root) do
        unless ISOLATED_ENVIRONMENTS.include?(rails_env) && GitWorktree.new(root).linked? && Config.load(root).database?
          raise Error, "Database URL overrides require isolation in a linked development or test checkout"
        end
        DatabaseUrls.run(arguments, roles:)
      end
    end

    def info
      Dir.chdir(root) do
        @config = Config.load(root)
        @worktree = GitWorktree.new(root)
        id = worktree.identity if worktree.linked?
        store = StateStore.new(worktree, config) if worktree.linked?

        data = {
          "app" => config.name,
          "root" => worktree.root,
          "app_root" => worktree.app_root,
          "linked" => worktree.linked?,
          "identity" => id,
          "service_name" => config.service_name(worktree),
          "port" => (config.portless? ? nil : config.port(worktree)),
          "url" => config.url(worktree),
          "services" => config.service_ports(worktree),
          "setup_completed" => (store ? File.exist?(store.setup_marker_path) : nil),
          "database" => if config.database?
            {
              "strategy" => config.database_strategy,
              "prune" => config.prune?,
              "conventional_estimates" => {
                "development" => config.database("development", identity: id),
                "test" => config.database("test", identity: id)
              }
            }
          else
            false
          end
        }
        data
      end
    end

    private
      def run_setup(reset:, strategy:, agent_hook: false, start_server: false)
        DatabaseUrls.require_isolation!
        raise Error, "Setup requires development or test" unless ISOLATED_ENVIRONMENTS.include?(rails_env)
        raise Error, "The server requires development" if start_server && !development?
        Dir.chdir(root) do
          @config = Config.load(root, strategy:)
          @worktree = GitWorktree.new(root)
          # Claiming a replacement can reclaim databases before prepare runs.
          if reset
            raise Error, "Reset requires a linked development checkout" unless linked_development?
            raise Error, "Cannot run reset with database: false. Railtree cannot verify the target databases." unless config.database?
            raise Error, "Configure reset in your custom setup.command" if config.setup_command
          end
          if strategy
            raise Error, "Database strategies require a linked development checkout" unless linked_development?
            raise Error, "Database strategies require managed setup" if config.setup_command || !config.database?
          end
          return if agent_hook && !needs_agent_setup?

          if config.database? && ISOLATED_ENVIRONMENTS.include?(rails_env) && worktree.linked?
            DatabaseUrls.check_management!(environment)
          end

          summary = $stdout
          $stdout = $stderr if agent_hook

          with_checkout_lock(nil) do
            return if agent_hook && !needs_agent_setup?
            link_files if development?
            registry = Registry.new(worktree, config)
            begin
              registry.claim!
            rescue Registry::Replacement
              raise unless linked_development? && config.prune? && registry.registered_server?
              cleanup("prepare")
              registry.claim!
            end
            prepare(reset:)
          end
          report(summary)

          if start_server
            puts "\n== Starting development server =="
            $stdout.flush
            start_server_process
          end
        ensure
          $stdout = STDOUT
        end
      end

      def run_cleanup(action, dry_run: false)
        DatabaseUrls.require_isolation!
        raise Error, "Worktree cleanup requires development" unless development?

        Dir.chdir(root) do
          @config = Config.load(root)
          @worktree = GitWorktree.new(root)
          raise Error, "Only a linked worktree can be archived" if action == "archive" && !worktree.linked?

          DatabaseUrls.check_management!(environment)
          with_checkout_lock(action) do
            link_files if development?
            cleanup(action, dry_run:)
            FileUtils.rm_f(marker_path) if action == "archive" && !dry_run
          end
        end
      end

      def rails_env
        environment.fetch("RAILS_ENV", environment.fetch("RACK_ENV", "development"))
      end

      def development? = rails_env == "development"

      def linked_development?
        development? && worktree.linked?
      end

      def store
        StateStore.new(worktree, config)
      end

      def marker_path
        store.setup_marker_path
      end

      def start_server_process
        command = config.server_command
        command ||= File.executable?("bin/dev") ? [ "bin/dev" ] : [ "bin/rails", "server" ]
        Server.start(config, worktree, command)
      end

      def needs_agent_setup?
        linked_development? && !File.exist?(marker_path)
      end

      # Even a fresh setup can overlap a one-time copy in the same checkout.
      def with_checkout_lock(action)
        lock_setup = !action && config.database?
        return yield unless linked_development? && (action == "archive" || lock_setup)

        store.with_lock(store.setup_lock_path, "Cannot lock worktree setup") { yield }
      end

      def cleanup(action, dry_run: false)
        require_relative "registry"
        registry = Registry.new(worktree, config)
        targets = registry.run(action, dry_run:)
        if targets.empty?
          puts "No orphan worktree databases to prune." if dry_run
          return
        end

        runner = 'require "railtree/databases"; begin; Railtree::Databases.run(ARGV.fetch(0), dry_run: ARGV[1] == "true"); rescue Railtree::Error => error; abort error.message; end'
        out = dry_run ? :out : :err
        variables = { "RAILS_ENV" => "development", "RAILTREE_MANAGEMENT" => "1" }
        variables["RAILTREE_RECLAIM"] = worktree.identity if action == "prepare" && targets.include?(worktree.root)
        variables["RAILTREE_INSPECT"] = "1" if dry_run
        success = system(variables, "bin/rails", "runner", runner, action, dry_run.to_s, out:)
        if action == "prepare"
          # A failed boot can be tolerated only if this instance owns its registration.
          if registry.run(action).include?(worktree.root)
            raise Error, "Previous checkout cleanup failed. Resolve the problem and retry bin/worktree."
          end
          warn "Orphan cleanup failed. Retry bin/worktree prune." unless success
        elsif !success
          raise Error, "Worktree #{action} failed"
        end
      end

      def copied_primary?
        require_relative "registry"
        Registry.new(worktree, config).copied_primary?
      end

      def copy_environment(reset: false)
        {
          "RAILTREE_SETUP" => worktree.identity,
          "RAILTREE_DATABASE_STRATEGY" => config.database_strategy,
          "RAILTREE_RESET" => (reset ? "1" : nil)
        }
      end

      def prepare(reset:)
        @app_url = config.url(worktree) if development?

        copy_setup = linked_development? && (config.copy? || (reset && copied_primary?))

        # Child processes inherit file descriptors, so send their output where ours goes.
        out = $stdout.equal?($stderr) ? :err : :out
        setup_environment = linked_development? ? { "SKIP_TEST_DATABASE" => "1" } : {}
        test_environment = { "RAILS_ENV" => "test" }
        if linked_development? && (config.prune? || config.copy?)
          setup_environment.merge!(copy_environment)
          test_environment.merge!(copy_environment)
        end

        FileUtils.rm_f(marker_path) if linked_development? && config.provision?
        if config.setup_command
          cleanup("prepare") if config.prune? && linked_development?
          setup_environment.delete("SKIP_TEST_DATABASE")
          if config.prune? && linked_development?
            FileUtils.rm_f(marker_path)
            setup_id = setup_environment["RAILTREE_SETUP_ID"] = SecureRandom.uuid
          end
          command(setup_environment, *config.setup_command, out:)
          Registry.new(worktree, config).verify_setup!(setup_id) if setup_id
        elsif config.database?
          has_bin_setup = File.executable?("bin/setup") && File.read("bin/setup").include?("--skip-server")
          if has_bin_setup
            if copy_setup
              command(copy_environment(reset:), "bin/rails", "railtree:pre_setup", out:)
              reset = false
            elsif config.prune? && linked_development?
              cleanup("prepare")
            end
            command(setup_environment, "bin/setup", "--skip-server", *("--reset" if reset), out:)
            command({}, "bin/rails", "db:seed", out:) if config.seed? && !reset
            task = reset ? "db:reset" : "db:prepare"
            command(test_environment, "bin/rails", task, out:) if linked_development?
          elsif linked_development?
            warn "Skipping bin/setup without --skip-server support. Set setup.command to customize setup." if File.exist?("bin/setup")
            # Single-boot development setup: combines cleanup, copy/reset, db:prepare,
            # metadata initialization, and optional db:seed in one Rails process.
            dev_env = setup_environment.merge(copy_environment(reset:))
            command(dev_env, "bin/rails", "railtree:setup", out:)
            test_task = (reset && !copy_setup) ? "db:reset" : "db:prepare"
            command(test_environment, "bin/rails", test_task, out:)
          else
            warn "Skipping bin/setup without --skip-server support. Set setup.command to customize setup." if File.exist?("bin/setup")
            task = reset ? "db:reset" : "db:prepare"
            command(setup_environment, "bin/rails", task, out:)
            command({}, "bin/rails", "db:seed", out:) if config.seed? && !reset
          end
        end

        if linked_development?
          command({}, "bin/rails", "runner", "Railtree::Target.provision!", out:) if config.provision?
          store.touch(marker_path)
        end
      end

      def link_files
        key_from_environment = !environment["RAILS_MASTER_KEY"].to_s.empty?
        config.link_files.each do |file|
          next if file == Config::MASTER_KEY && key_from_environment

          worktree.link_file(file)
        end

        if config.require_master_key? && !key_from_environment && !File.file?(Config::MASTER_KEY)
          raise Error, "Missing credentials key. Restore #{Config::MASTER_KEY} in the main checkout and rerun bin/worktree, " \
            "or set RAILS_MASTER_KEY. Existing worktree keys and symlinks are never overwritten."
        end
      end

      def command(environment, *arguments, out:)
        system(environment.merge("RAILTREE_MANAGEMENT" => "1"), *arguments, out:) || raise(Error, "#{arguments.join(" ")} failed")
      end

      def report(io)
        return unless development?

        identity = worktree.identity if worktree.linked?
        io.puts
        io.puts "Worktree: #{identity}" if identity
        if config.prune? && identity
          io.puts "Development database: #{config.database("development", identity:)}"
          recorded_roles.each do |role|
            io.puts "Development #{role} database: #{config.database("development", role, identity:)}"
          end
          io.puts "Test database: #{config.database("test", identity:)}"
        end
        io.puts "App URL: #{@app_url}"
        io.puts "Start Rails: bin/worktree server"
        config.notes.each { |note| io.puts note }
      end

      def recorded_roles
        data = store.read_json(store.registry_path, invalid_message: "")
        Array(data&.dig("worktrees", worktree.root, "databases"))
      rescue Error
        []
      end
  end
end
