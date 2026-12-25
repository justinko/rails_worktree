require "fileutils"
require "securerandom"
require_relative "workspace"

module Railtree
  # Prepares a checkout for development (invoked by Railtree::Workspace / Railtree::CLI).
  # Orca, Codex, and Claude Code run it for new worktrees; it is also safe to rerun by hand.
  class Setup
    attr_reader :workspace

    def initialize(workspace)
      @workspace = workspace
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
        raise Error, "Setup requires development or test" unless ISOLATED_ENVIRONMENTS.include?(workspace.rails_env)
        raise Error, "The server requires development" if start_server && !workspace.development?

        workspace.in_root do
          validate_options!(reset:, strategy:)
          return if agent_hook && !needs_agent_setup?

          if workspace.config.database.enabled? && ISOLATED_ENVIRONMENTS.include?(workspace.rails_env) && workspace.worktree.linked?
            DatabaseUrls.check_management!(workspace.environment)
          end

          progress_io = agent_hook ? workspace.stderr : workspace.stdout
          child_out = agent_hook ? :err : :out
          app_url = nil

          workspace.with_checkout_lock do
            return if agent_hook && !needs_agent_setup?
            workspace.link_files if workspace.development?
            reclaim = claim_or_reclaim!(reset:, out: child_out)
            app_url = prepare(reset:, reclaim:, out: child_out)
          end

          report(app_url)

          if start_server
            progress_io.puts "\n== Starting development server =="
            progress_io.flush
            workspace.start_server_process
          end
        end
      end

      def validate_options!(reset:, strategy:)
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

      def claim_or_reclaim!(reset:, out:)
        workspace.registry.claim!
        nil
      rescue Registry::Replacement
        unless workspace.linked_development? && workspace.config.database.prune? && workspace.registry.registered_server?
          raise
        end
        # Only the reset task can validate and stage the exact copy before it
        # runs verified replacement cleanup. Never pass this grant to bin/setup.
        if reset && workspace.config.database.copy?
          raise unless workspace.store.missing?(workspace.marker_path)
          return workspace.worktree.identity
        end
        workspace.run_cleanup("prepare", out:)
        workspace.registry.claim!
        nil
      end

      def needs_agent_setup?
        workspace.linked_development? && !File.exist?(workspace.marker_path)
      end

      def prepare(reset:, reclaim:, out:)
        config = workspace.config
        db = config.database
        app_url = config.url(workspace.worktree, environment: workspace.environment) if workspace.development?

        copy_setup = workspace.linked_development? && (db.copy? || (reset && workspace.registry.copied_primary?))
        setup_environment = workspace.linked_development? ? { "SKIP_TEST_DATABASE" => "1" } : {}
        test_environment = { "RAILS_ENV" => "test" }
        if workspace.linked_development? && (db.prune? || db.copy?)
          setup_environment.merge!(workspace.copy_environment)
          test_environment.merge!(workspace.copy_environment)
        end

        FileUtils.rm_f(workspace.marker_path) if workspace.linked_development? && config.setup.provision?

        if config.setup.command
          prepare_custom(setup_environment, out:)
        elsif db.enabled?
          prepare_managed(reset:, reclaim:, copy_setup:, setup_environment:, test_environment:, out:)
        end

        if workspace.linked_development?
          workspace.run_command({}, "bin/rails", "runner", "Railtree::Railtie.cli_provision!", out:) if config.setup.provision?
          workspace.store.touch(workspace.marker_path)
        end

        app_url
      end

      def prepare_custom(setup_environment, out:)
        workspace.run_cleanup("prepare", out:) if workspace.config.database.prune? && workspace.linked_development?
        setup_environment.delete("SKIP_TEST_DATABASE")
        if workspace.config.database.prune? && workspace.linked_development?
          FileUtils.rm_f(workspace.marker_path)
          setup_id = setup_environment[Env::SETUP_ID] = SecureRandom.uuid
        end
        workspace.run_command(setup_environment, *workspace.config.setup.command, out:)
        workspace.registry.verify_setup!(setup_id) if setup_id
      end

      def prepare_managed(reset:, reclaim:, copy_setup:, setup_environment:, test_environment:, out:)
        config = workspace.config
        copy_env = workspace.copy_environment(reset:) if workspace.linked_development?
        copy_env[Env::RECLAIM] = reclaim if reclaim
        has_bin_setup = File.executable?("bin/setup") && File.read("bin/setup").include?("--skip-server")
        if has_bin_setup
          if copy_setup
            workspace.run_command(copy_env, "bin/rails", "railtree:pre_setup", out:)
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
          dev_env = setup_environment.merge(copy_env)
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
          workspace.stderr.puts "Skipping bin/setup without --skip-server support. Set setup.command to customize setup."
        end
      end

      def report(app_url)
        return unless workspace.development?

        config = workspace.config
        identity = workspace.worktree.identity if workspace.worktree.linked?
        stdout = workspace.stdout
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
