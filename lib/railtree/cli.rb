require "json"
require "optparse"
require "pathname"
require_relative "setup"

module Railtree
  class CLI
    USAGE = <<~USAGE
      Usage: bin/worktree [command] [options]

      Commands:
        up [--strategy=S] [--reset]                 Set up checkout and start server (default)
        setup [--strategy=S] [--reset]              Set up checkout without starting server
        server                                      Start server without running setup
        reset [--strategy=S]                        Discard checkout databases and rebuild
        adopt IDENTITY                              Accept reviewed databases from an earlier checkout
        prune [--dry-run]                           Remove registered orphan PostgreSQL databases
        archive                                     Remove this linked checkout's databases
        template status|refresh|remove              Inspect, rebuild, or clear seeded templates
        exec [--roles=R] console|runner|dbconsole   Run a Rails command with explicit database URLs
        doctor [--json] [--strict]                  Check isolation and report shared resources
        info [--json]                               Show checkout identity, port, URL, and database estimates
        hook [claude]                               Run once-per-checkout agent hook
        version                                     Print Railtree version
        help                                        Show this help message
    USAGE

    def initialize(root, environment: ENV, stdout: $stdout, stdin: $stdin)
      @root = File.expand_path(root)
      @environment = environment
      @stdout = stdout
      @stdin = stdin
    end

    def run(arguments)
      args = arguments.dup
      command = if args.empty? || args.first.start_with?("-")
        case args.first
        when "-h", "--help"
          @stdout.puts USAGE
          return
        when "-v", "--version"
          @stdout.puts Railtree::VERSION
          return
        else
          "up"
        end
      else
        args.shift
      end

      setup = Setup.new(@root, environment: @environment)
      case command
      when "help"
        no_extra_args!(args, "help")
        @stdout.puts USAGE
      when "version"
        no_extra_args!(args, "version")
        @stdout.puts Railtree::VERSION
      when "up"
        options = parse_setup_options!(args, "up")
        setup.up(reset: options[:reset], strategy: options[:strategy])
      when "setup"
        options = parse_setup_options!(args, "setup")
        setup.setup(reset: options[:reset], strategy: options[:strategy])
      when "reset"
        options = parse_reset_options!(args)
        setup.setup(reset: true, strategy: options[:strategy])
      when "server"
        no_extra_args!(args, "server")
        setup.server
      when "adopt"
        raise Error, "Usage: bin/worktree adopt IDENTITY" unless args.size == 1
        setup.adopt(args.first)
      when "prune"
        options = parse_prune_options!(args)
        setup.prune(dry_run: options[:dry_run])
      when "archive"
        no_extra_args!(args, "archive")
        setup.archive
      when "template"
        action = args.shift
        unless action && args.empty? && Setup::TEMPLATE_ACTIONS.include?(action)
          raise Error, "Usage: bin/worktree template status|refresh|remove"
        end
        setup.template(action)
      when "exec"
        roles, rest = parse_exec_options!(args)
        setup.exec(rest, roles:)
      when "doctor"
        doctor(args)
      when "info"
        options = parse_info_options!(args)
        print_info(setup.info, json: options[:json])
      when "hook"
        run_hook(args, setup)
      else
        raise Error, "Unknown command: #{command}\n\n#{USAGE}"
      end
    rescue OptionParser::ParseError => error
      abort "#{error.message}\n\n#{USAGE}"
    rescue Error => error
      abort error.message
    end

    private
      def no_extra_args!(args, command)
        raise Error, "Unexpected argument(s) for #{command}: #{args.join(" ")}" unless args.empty?
      end

      def parse_setup_options!(args, command)
        options = { reset: false, strategy: nil }
        parser = OptionParser.new do |opts|
          opts.require_exact = true
          opts.on("--reset") { options[:reset] = true }
          opts.on("--strategy=STRATEGY", String) do |value|
            raise Error, "Use --strategy=fresh, clone or seeded once" if options[:strategy]
            options[:strategy] = value
          end
        end
        # Ruby 3.3's OptionParser requires a separate value in exact mode.
        args = args.flat_map { |arg| arg.start_with?("--strategy=") ? arg.split("=", 2) : arg }
        parser.parse!(args)
        no_extra_args!(args, command)
        options
      end

      def parse_reset_options!(args)
        options = { strategy: nil }
        parser = OptionParser.new do |opts|
          opts.on("--strategy=STRATEGY", String) do |value|
            raise Error, "Use --strategy=fresh, clone or seeded once" if options[:strategy]
            options[:strategy] = value
          end
        end
        parser.parse!(args)
        no_extra_args!(args, "reset")
        options
      end

      def parse_prune_options!(args)
        options = { dry_run: false }
        parser = OptionParser.new do |opts|
          opts.on("--dry-run") { options[:dry_run] = true }
        end
        parser.parse!(args)
        no_extra_args!(args, "prune")
        options
      end

      def doctor(args)
        require_relative "doctor"
        json = strict = false
        OptionParser.new do |opts|
          opts.require_exact = true
          opts.on("--json") { json = true }
          opts.on("--strict") { strict = true }
        end.parse!(args)
        no_extra_args!(args, "doctor")
        checks = Doctor.new(@root, @environment).run
        warnings = checks.count { |item| item["status"] == "warn" }
        errors = checks.count { |item| item["status"] == "error" }
        if json
          @stdout.puts JSON.pretty_generate(checks:, warnings:, errors:)
        else
          checks.each do |item|
            @stdout.puts "#{item.fetch("status").upcase.ljust(5)} #{item.fetch("check")}  #{item.fetch("message")}"
          end
          @stdout.puts "#{warnings} warnings, #{errors} errors"
        end
        exit 1 if errors.positive? || (strict && warnings.positive?)
      end

      def parse_info_options!(args)
        options = { json: false }
        parser = OptionParser.new do |opts|
          opts.on("--json") { options[:json] = true }
        end
        parser.parse!(args)
        no_extra_args!(args, "info")
        options
      end

      def parse_exec_options!(args)
        roles = "primary"
        parser = OptionParser.new do |opts|
          opts.on("--roles=ROLES", String) { |value| roles = value }
        end
        # Stop at the first non-option argument so Rails flags (e.g. `runner -e test`)
        # are passed straight through.
        parser.order!(args)
        [ roles, args ]
      end

      def run_hook(args, setup)
        mode = args.shift
        no_extra_args!(args, "hook")
        case mode
        when nil
          setup.setup(agent_hook: true)
        when "claude"
          payload = @stdin.read
          unless payload.strip.empty?
            cwd = JSON.parse(payload).fetch("cwd")
            target = find_worktree_bin(cwd)
            if target && File.realpath(File.expand_path("..", File.dirname(target))) != File.realpath(@root)
              exec(target, "hook")
            end
          end
          setup.setup(agent_hook: true)
        else
          raise Error, "Usage: bin/worktree hook [claude]"
        end
      rescue JSON::ParserError, KeyError
        raise Error, "Expected Claude Code hook JSON with cwd on stdin"
      end

      def find_worktree_bin(cwd)
        Pathname(cwd).realpath.ascend do |path|
          script = path.join("bin/worktree")
          return script.to_s if script.executable?
          break if path.join(".git").exist?
        end
        nil
      end

      def print_info(data, json:)
        if json
          @stdout.puts JSON.pretty_generate(data)
          return
        end

        @stdout.puts "App: #{data["app"]}"
        @stdout.puts "Linked: #{data["linked"]}"
        @stdout.puts "Identity: #{data["identity"]}" if data["identity"]
        @stdout.puts "URL: #{data["url"]}"
        @stdout.puts "Port: #{data["port"]}" if data["port"]
        data["services"].each { |name, port| @stdout.puts "#{name} port: #{port}" }
        if data["database"].is_a?(Hash)
          db = data["database"]
          @stdout.puts "Database strategy: #{db["strategy"]}"
          @stdout.puts "Estimated database names (conventional server names only):"
          db.fetch("conventional_estimates").each { |env, name| @stdout.puts "  #{env}: #{name}" }
        else
          @stdout.puts "Database: disabled"
        end
      end
  end
end
