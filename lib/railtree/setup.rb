require "fileutils"
require "securerandom"
require_relative "server"

module Railtree
  # Prepares a checkout for development (bin/worktree). Orca, Codex, and Claude Code run it when
  # they create a worktree; it is also safe to rerun by hand.
  #
  #   --skip-server  prepare only, do not exec bin/dev
  #   --reset        discard checkout data and rebuild with the selected strategy
  #   --agent-hook   for agent session hooks: only act in a linked worktree that has not been set
  #                  up yet, send progress to stderr and a short summary to stdout
  class Setup
    TEMPLATE_ACTIONS = %w[template:status template:refresh template:remove].freeze

    def self.marker_path(worktree, config)
      worktree.git_path("railtree-#{config.name}-setup")
    end

    attr_reader :root, :config, :worktree, :environment

    def initialize(root, environment: ENV)
      @root = File.expand_path(root)
      @environment = environment
    end

    def run(arguments)
      DatabaseUrls.require_isolation!
      if arguments.first == "with-database-urls"
        return Dir.chdir(root) do
          unless ISOLATED_ENVIRONMENTS.include?(rails_env) && GitWorktree.new(root).linked? && Config.load(root).database?
            raise Error, "Database URL overrides require isolation in a linked development or test checkout"
          end
          DatabaseUrls.run(arguments.drop(1))
        end
      end
      raise Error, DatabaseUrls::USAGE if arguments.include?("with-database-urls")

      strategies = arguments.grep(/\A--database-strategy/)
      if strategies.any? && (strategies.length != 1 || !strategies.first.start_with?("--database-strategy="))
        raise Error, "Use --database-strategy=fresh, clone or seeded once"
      end
      strategy = strategies.first&.delete_prefix("--database-strategy=")
      template = arguments.find { |arg| arg.start_with?("template:") }
      if template && (!arguments.one? || !TEMPLATE_ACTIONS.include?(template))
        raise Error, "Usage: bin/worktree template:status, template:refresh or template:remove"
      end
      action = arguments.find { |argument| %w[prune archive].include?(argument) }
      if action
        raise Error, "Usage: bin/worktree #{action}" unless arguments.one?
        raise Error, "Worktree cleanup requires development" unless development?
      end
      arguments = arguments.dup
      agent_hook = arguments.delete("--agent-hook")
      reset = arguments.include?("--reset")
      skip_server = agent_hook || arguments.include?("--skip-server")

      Dir.chdir(root) do
        @config = Config.load(root, strategy:)
        @worktree = GitWorktree.new(root)
        if strategy || template
          raise Error, "Database strategies require a linked development checkout" unless linked_development?
          raise Error, "Database strategies require managed setup" if config.setup_command || !config.database?
        end
        return start_server if arguments == ["--server"] && !agent_hook
        raise Error, "Only a linked worktree can be archived" if action == "archive" && !worktree.linked?
        return if agent_hook && !needs_agent_setup?

        if action || (config.database? && ISOLATED_ENVIRONMENTS.include?(rails_env) && worktree.linked?)
          DatabaseUrls.check_environment!(environment, management: true)
        end
        if template
          raise Error, "Template commands require database_strategy: seeded" unless config.database_strategy == "seeded"
          link_files
          return command(copy_environment, "bin/rails", "railtree:#{template}", out: :out)
        end

        summary = $stdout
        $stdout = $stderr if agent_hook

        with_checkout_lock(action) do
          return if agent_hook && !needs_agent_setup?
          link_files if development?
          if action
            cleanup(action)
            FileUtils.rm_f(marker_path) if action == "archive"
            return
          end
          prepare(reset:)
        end
        report(summary)

        unless skip_server
          puts "\n== Starting development server =="
          $stdout.flush
          start_server
        end
      ensure
        $stdout = STDOUT
      end
    rescue Error => error
      abort error.message
    end

    private
      def rails_env
        environment.fetch("RAILS_ENV", environment.fetch("RACK_ENV", "development"))
      end

      def development? = rails_env == "development"

      def linked_development?
        development? && worktree.linked?
      end

      def marker_path
        self.class.marker_path(worktree, config)
      end

      def start_server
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

        File.open(worktree.git_path("#{config.name}-setup.lock"), "a") do |lock|
          raise Error, "Cannot lock worktree setup" unless lock.flock(File::LOCK_EX)
          yield
        end
      end

      def cleanup(action)
        require_relative "registry"
        registry = Registry.new(worktree, config)
        targets = registry.run(action)
        return if targets.empty?

        runner = 'require "railtree/databases"; Railtree::Databases.run(ARGV.fetch(0))'
        success = system({ "RAILS_ENV" => "development" }, "bin/rails", "runner", runner, action, out: :err)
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

      def copy_environment
        { "RAILTREE_SETUP" => worktree.identity, "RAILTREE_DATABASE_STRATEGY" => config.database_strategy }
      end

      def prepare(reset:)
        raise Error, "Cannot run --reset with database: false. Railtree cannot verify the target databases." if reset && !config.database?
        raise Error, "Configure reset in your custom setup command" if reset && config.setup_command
        @app_url = config.url(worktree) if development?
        # Copy resets run preparation cleanup in Rails after strategy validation.
        copy_setup = linked_development? && (config.copy? || (reset && copied_primary?))
        cleanup("prepare") if config.prune? && linked_development? && !(reset && copy_setup)

        # Child processes inherit file descriptors, so send their output where ours goes.
        out = $stdout.equal?($stderr) ? :err : :out
        setup_environment = linked_development? ? { "SKIP_TEST_DATABASE" => "1" } : {}
        test_environment = { "RAILS_ENV" => "test" }
        if linked_development? && (config.prune? || config.copy?)
          setup_environment.merge!(copy_environment)
          test_environment.merge!(copy_environment)
        end
        if config.setup_command
          setup_environment.delete("SKIP_TEST_DATABASE")
          if config.prune? && linked_development?
            FileUtils.rm_f(marker_path)
            setup_id = setup_environment["RAILTREE_SETUP_ID"] = SecureRandom.uuid
          end
          command(setup_environment, *config.setup_command, out:)
          Registry.new(worktree, config).verify_setup!(setup_id) if setup_id
        elsif config.database?
          if copy_setup
            tasks = []
            tasks << "railtree:reset" if reset
            tasks << "railtree:prepare" if config.copy?
            command(copy_environment, "bin/rails", *tasks, out:)
            reset = false
          end
          task = reset ? "db:reset" : "db:prepare"
          if File.executable?("bin/setup") && File.read("bin/setup").include?("--skip-server")
            command(setup_environment, "bin/setup", "--skip-server", *("--reset" if reset), out:)
          else
            warn "Skipping bin/setup without --skip-server support. Set setup_command to customize setup." if File.exist?("bin/setup")
            command(setup_environment, "bin/rails", task, out:)
          end
          command("bin/rails", "db:seed", out:) if config.seed? && !reset
          command(test_environment, "bin/rails", task, out:) if linked_development?
        end

        FileUtils.touch(marker_path) if linked_development?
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

      def command(*arguments, out:)
        system(*arguments, out:) || raise(Error, "#{arguments.grep(String).join(" ")} failed")
      end

      def report(io)
        return unless development?

        identity = worktree.identity if worktree.linked?
        io.puts
        io.puts "Worktree: #{identity}" if identity
        if config.prune? && identity
          io.puts "Development database: #{config.database("development", identity:)}"
          config.databases.each do |role|
            io.puts "Development #{role} database: #{config.database("development", role, identity:)}"
          end
          io.puts "Test database: #{config.database("test", identity:)}"
        end
        io.puts "App URL: #{@app_url}"
        io.puts "Start Rails: bin/worktree --server"
        config.notes.each { |note| io.puts note }
      end
  end
end
