require "json"
require "optparse"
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
        hook                                        Run once-per-checkout agent hook
        version                                     Print Railtree version
        help                                        Show this help message
    USAGE

    def self.start(root, arguments = ARGV, environment: ENV, stdout: $stdout, stderr: $stderr)
      status = new(root, environment:, stdout:, stderr:).run(arguments)
      exit status unless status.zero?
    rescue OptionParser::ParseError => error
      abort "#{error.message}\n\n#{USAGE}"
    rescue Error => error
      abort error.message
    end

    def initialize(root, environment: ENV, stdout: $stdout, stderr: $stderr)
      @root = File.expand_path(root)
      @environment = environment
      @stdout = stdout
      @stderr = stderr
    end

    def run(arguments)
      args = arguments.dup
      command = extract_command!(args)

      case command
      when "help"
        no_extra_args!(args, "help")
        @stdout.puts USAGE
        0
      when "version"
        no_extra_args!(args, "version")
        @stdout.puts Railtree::VERSION
        0
      when "up"
        options = parse_setup_options!(args, "up")
        setup_runner.up(reset: options[:reset], strategy: options[:strategy])
        0
      when "setup"
        options = parse_setup_options!(args, "setup")
        setup_runner.setup(reset: options[:reset], strategy: options[:strategy])
        0
      when "reset"
        options = parse_reset_options!(args)
        setup_runner.setup(reset: true, strategy: options[:strategy])
        0
      when "server"
        no_extra_args!(args, "server")
        workspace.server
        0
      when "adopt"
        raise Error, "Usage: bin/worktree adopt IDENTITY" unless args.size == 1
        workspace.adopt(args.first)
        0
      when "prune"
        options = parse_prune_options!(args)
        workspace.prune(dry_run: options[:dry_run])
        0
      when "archive"
        no_extra_args!(args, "archive")
        workspace.archive
        0
      when "template"
        action = args.shift
        unless action && args.empty? && Workspace::TEMPLATE_ACTIONS.include?(action)
          raise Error, "Usage: bin/worktree template status|refresh|remove"
        end
        workspace.template(action)
        0
      when "exec"
        roles, rest = parse_exec_options!(args)
        workspace.exec(rest, roles:)
        0
      when "doctor"
        doctor(args)
      when "info"
        options = parse_info_options!(args)
        print_info(workspace.info, json: options[:json])
        0
      when "hook"
        no_extra_args!(args, "hook")
        setup_runner.setup(agent_hook: true)
        0
      else
        raise Error, "Unknown command: #{command}\n\n#{USAGE}"
      end
    end

    private
      def workspace
        Workspace.new(@root, environment: @environment, stdout: @stdout, stderr: @stderr)
      end

      def setup_runner
        Setup.new(@root, environment: @environment, stdout: @stdout, stderr: @stderr)
      end

      def extract_command!(args)
        return "up" if args.empty?
        if args.first.start_with?("-")
          case args.first
          when "-h", "--help"
            args.shift
            "help"
          when "-v", "--version"
            args.shift
            "version"
          else
            "up"
          end
        else
          args.shift
        end
      end

      def no_extra_args!(args, command)
        raise Error, "Unexpected argument(s) for #{command}: #{args.join(" ")}" unless args.empty?
      end

      # Ruby 3.3's OptionParser requires a separate value token when require_exact = true.
      # Split --flag=value only for declared value options before the first non-option
      # (when order: true) or before `--`, so trailing script arguments are never altered.
      def parse_options!(args, command, value_options: [], order: false)
        normalized = normalize_value_options(args, value_options:, stop_at_non_option: order)
        parser = OptionParser.new do |opts|
          opts.require_exact = true
          yield opts
        end
        if order
          parser.order!(normalized)
          args.replace(normalized)
        else
          parser.parse!(normalized)
          no_extra_args!(normalized, command)
          args.replace(normalized)
        end
      end

      def normalize_value_options(args, value_options:, stop_at_non_option:)
        return args.dup if value_options.empty?

        result = []
        stopped = false
        args.each do |arg|
          if stopped
            result << arg
          elsif arg == "--"
            stopped = true
            result << arg
          elsif stop_at_non_option && !arg.start_with?("-")
            stopped = true
            result << arg
          elsif value_options.any? { |opt| arg.start_with?("#{opt}=") }
            result.concat(arg.split("=", 2))
          else
            result << arg
          end
        end
        result
      end

      def parse_setup_options!(args, command)
        options = { reset: false, strategy: nil }
        parse_options!(args, command, value_options: %w[--strategy]) do |opts|
          opts.on("--reset") { options[:reset] = true }
          opts.on("--strategy=STRATEGY", String) do |value|
            raise Error, "Use --strategy=fresh, clone or seeded once" if options[:strategy]
            options[:strategy] = value
          end
        end
        options
      end

      def parse_reset_options!(args)
        options = { strategy: nil }
        parse_options!(args, "reset", value_options: %w[--strategy]) do |opts|
          opts.on("--strategy=STRATEGY", String) do |value|
            raise Error, "Use --strategy=fresh, clone or seeded once" if options[:strategy]
            options[:strategy] = value
          end
        end
        options
      end

      def parse_prune_options!(args)
        options = { dry_run: false }
        parse_options!(args, "prune") do |opts|
          opts.on("--dry-run") { options[:dry_run] = true }
        end
        options
      end

      def parse_info_options!(args)
        options = { json: false }
        parse_options!(args, "info") do |opts|
          opts.on("--json") { options[:json] = true }
        end
        options
      end

      def parse_exec_options!(args)
        roles = nil
        parse_options!(args, "exec", value_options: %w[--roles], order: true) do |opts|
          opts.on("--roles=ROLES", String) do |value|
            raise Error, "Specify --roles once" if roles
            roles = value
          end
        end
        [ roles || "primary", args ]
      end

      def doctor(args)
        require_relative "doctor"
        json = strict = false
        parse_options!(args, "doctor") do |opts|
          opts.on("--json") { json = true }
          opts.on("--strict") { strict = true }
        end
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
        (errors.positive? || (strict && warnings.positive?)) ? 1 : 0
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
