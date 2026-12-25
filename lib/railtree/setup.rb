require "fileutils"
require "securerandom"
require_relative "workspace"

module Railtree
  # Prepares a checkout for development (invoked by Railtree::CLI / bin/worktree).
  # Orca, Codex, and Claude Code run it for new worktrees; it is also safe to rerun by hand.
  class Setup
    attr_reader :root, :environment, :stdout, :stderr

    def initialize(root, environment: ENV, stdout: $stdout, stderr: $stderr)
      @root = File.expand_path(root)
      @environment = environment
      @stdout = stdout
      @stderr = stderr
    end

    def up(reset: false, strategy: nil)
      run(reset:, strategy:, start_server: true)
    end

    def setup(reset: false, strategy: nil, agent_hook: false)
      run(reset:, strategy:, agent_hook:, start_server: false)
    end

    private
      def run(reset:, strategy:, agent_hook: false, start_server: false)
        DatabaseUrls.require_isolation!
        workspace = Workspace.new(root, environment:, stdout:, stderr:, strategy:)
        raise Error, "Setup requires development or test" unless ISOLATED_ENVIRONMENTS.include?(workspace.rails_env)
        raise Error, "The server requires development" if start_server && !workspace.development?

        workspace.in_root do
          validate_options!(workspace, reset:, strategy:)
          return if agent_hook && !needs_agent_setup?(workspace)

          if workspace.config.database.enabled? && ISOLATED_ENVIRONMENTS.include?(workspace.rails_env) && workspace.worktree.linked?
            DatabaseUrls.check_management!(environment)
          end

          progress_io = agent_hook ? stderr : stdout
          child_out = agent_hook ? :err : :out
          app_url = nil

          workspace.with_checkout_lock do
            return if agent_hook && !needs_agent_setup?(workspace)
            workspace.link_files if workspace.development?
            claim_or_reclaim!(workspace, out: child_out)
            app_url = prepare(workspace, reset:, out: child_out)
          end

          report(workspace, app_url)

          if start_server
            progress_io.puts "\n== Starting development server =="
            progress_io.flush
            workspace.start_server_process
          end
        end
      end

      def validate_options!(workspace, reset:, strategy:)
        config = workspace.config
        if reset
          raise Error, "Reset requires a linked development checkout" unless workspace.linked_development?
          raise Error, "Cannot run reset with database: false. Railtree cannot verify the target databases." unless config.database.enabled?
          raise Error, "Configure reset in your custom setup.command" if config.setup.command
        end
        if strategy
          raise Error, "Database strategies require a linked development checkout" unless workspace.linked_development?
          raise Error, "Database strategies require managed setup" if config.setup.command || !config.database.enabled?
        end
      end

      def claim_or_reclaim!(workspace, out:)
        workspace.registry.claim!
      rescue Registry::Replacement
        unless workspace.linked_development? && workspace.config.database.prune? && workspace.registry.registered_server?
          raise
        end
        workspace.run_cleanup("prepare", out:)
        workspace.registry.claim!
      end

      def needs_agent_setup?(workspace)
        workspace.linked_development? && !File.exist?(workspace.marker_path)
      end

      def prepare(workspace, reset:, out:)
        config = workspace.config
        db = config.database
        app_url = config.url(workspace.worktree, environment:) if workspace.development?

        copy_setup = workspace.linked_development? && (db.copy? || (reset && workspace.registry.copied_primary?))
        setup_environment = workspace.linked_development? ? { "SKIP_TEST_DATABASE" => "1" } : {}
        test_environment = { "RAILS_ENV" => "test" }
        if workspace.linked_development? && (db.prune? || db.copy?)
          setup_environment.merge!(workspace.copy_environment)
          test_environment.merge!(workspace.copy_environment)
        end

        FileUtils.rm_f(workspace.marker_path) if workspace.linked_development? && config.setup.provision?

        if config.setup.command
          prepare_custom(workspace, setup_environment, out:)
        elsif db.enabled?
          prepare_managed(workspace, reset:, copy_setup:, setup_environment:, test_environment:, out:)
        end

        if workspace.linked_development?
          workspace.run_command({}, "bin/rails", "runner", "Railtree::Railtie.provision!", out:) if config.setup.provision?
          workspace.store.touch(workspace.marker_path)
        end

        app_url
      end

      def prepare_custom(workspace, setup_environment, out:)
        workspace.run_cleanup("prepare", out:) if workspace.config.database.prune? && workspace.linked_development?
        setup_environment.delete("SKIP_TEST_DATABASE")
        if workspace.config.database.prune? && workspace.linked_development?
          FileUtils.rm_f(workspace.marker_path)
          setup_id = setup_environment[Env::SETUP_ID] = SecureRandom.uuid
        end
        workspace.run_command(setup_environment, *workspace.config.setup.command, out:)
        workspace.registry.verify_setup!(setup_id) if setup_id
      end

      def prepare_managed(workspace, reset:, copy_setup:, setup_environment:, test_environment:, out:)
        config = workspace.config
        has_bin_setup = File.executable?("bin/setup") && File.read("bin/setup").include?("--skip-server")
        if has_bin_setup
          if copy_setup
            workspace.run_command(workspace.copy_environment(reset:), "bin/rails", "railtree:pre_setup", out:)
            reset = false
          elsif config.database.prune? && workspace.linked_development?
            workspace.run_cleanup("prepare", out:)
          end
          workspace.run_command(setup_environment, "bin/setup", "--skip-server", *("--reset" if reset), out:)
          workspace.run_command({}, "bin/rails", "db:seed", out:) if config.setup.seed? && !reset
          task = reset ? "db:reset" : "db:prepare"
          workspace.run_command(test_environment, "bin/rails", task, out:) if workspace.linked_development?
        elsif workspace.linked_development?
          warn_unsupported_bin_setup
          # Single-boot development setup: combines cleanup, copy/reset, db:prepare,
          # metadata initialization, and optional db:seed in one Rails process.
          dev_env = setup_environment.merge(workspace.copy_environment(reset:))
          workspace.run_command(dev_env, "bin/rails", "railtree:setup", out:)
          test_task = (reset && !copy_setup) ? "db:reset" : "db:prepare"
          workspace.run_command(test_environment, "bin/rails", test_task, out:)
        else
          warn_unsupported_bin_setup
          task = reset ? "db:reset" : "db:prepare"
          workspace.run_command(setup_environment, "bin/rails", task, out:)
          workspace.run_command({}, "bin/rails", "db:seed", out:) if config.setup.seed? && !reset
        end
      end

      def warn_unsupported_bin_setup
        if File.exist?("bin/setup")
          stderr.puts "Skipping bin/setup without --skip-server support. Set setup.command to customize setup."
        end
      end

      def report(workspace, app_url)
        return unless workspace.development?

        config = workspace.config
        identity = workspace.worktree.identity if workspace.worktree.linked?
        stdout.puts
        stdout.puts "Worktree: #{identity}" if identity
        if config.database.prune? && identity
          stdout.puts "Development database: #{config.database_name("development", identity:)}"
          workspace.registry.recorded_roles.each do |role|
            stdout.puts "Development #{role} database: #{config.database_name("development", role, identity:)}"
          end
          stdout.puts "Test database: #{config.database_name("test", identity:)}"
        end
        stdout.puts "App URL: #{app_url}"
        stdout.puts "Start Rails: bin/worktree server"
        config.setup.notes.each { |note| stdout.puts note }
      end
  end
end
