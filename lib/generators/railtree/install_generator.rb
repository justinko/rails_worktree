require "json"
require "rails/generators"
require "railtree/postgresql/client"

module Railtree
  module Generators
    class InstallGenerator < Rails::Generators::Base
      source_root File.expand_path("templates", __dir__)

      class_option :app_name, type: :string, desc: "Application name (defaults to the directory name)"
      class_option :portless, type: :boolean, default: false, desc: "Use Portless instead of local ports"
      class_option :database_strategy, type: :string, default: "fresh", enum: Config::STRATEGIES,
        desc: "Prepare normally, copy main or reuse a clean seeded primary"
      class_option :prune, type: :boolean, default: false, desc: "Prune registered PostgreSQL databases"
      class_option :orca, type: :boolean, default: false, desc: "Add Orca setup hooks"
      class_option :codex, type: :boolean, default: false, desc: "Add a Codex environment"
      class_option :claude, type: :boolean, default: false, desc: "Add a Claude Code session hook"

      # CLAUDE_PROJECT_DIR can name the main checkout. Find the app from the session directory.
      CLAUDE_HOOK = %q(ruby -rjson -rpathname -e 'dir = Pathname(JSON.parse($stdin.read).fetch("cwd")).realpath; ) +
        %q(dir.ascend { |path| script = path.join("bin/worktree"); exec(script.to_s, "hook") if script.executable?; break if path.join(".git").exist? }')

      def railtree_config
        validate_app_name!
        validate_clone_adapter! if options[:database_strategy] != "fresh"
        install_template "railtree.yml.tt", Config::FILE
      end

      def bin_script
        return unless install_template("bin/worktree.tt", "bin/worktree")
        chmod "bin/worktree", 0o755
      end

      def orca
        install_template "orca.yaml.tt", "orca.yaml" if options[:orca]
      end

      def codex
        install_template "environment.toml.tt", ".codex/environments/environment.toml" if options[:codex]
      end

      def claude
        return unless options[:claude]

        install_template "worktreeinclude.tt", ".worktreeinclude"
        settings_path = File.join(destination_root, ".claude/settings.json")
        settings = File.exist?(settings_path) ? JSON.parse(File.read(settings_path)) : {}
        session_start = ((settings["hooks"] ||= {})["SessionStart"] ||= [])
        return say_status(:identical, ".claude/settings.json", :blue) if session_start.to_s.include?("bin/worktree")

        session_start << { "matcher" => "startup",
          "hooks" => [ { "type" => "command", "command" => CLAUDE_HOOK, "timeout" => 900 } ] }
        create_file ".claude/settings.json", JSON.pretty_generate(settings) + "\n", force: true
      end

      def gitignore
        return unless options[:claude] && File.exist?(File.join(destination_root, ".gitignore"))
        return if File.read(File.join(destination_root, ".gitignore")).include?("/.claude/worktrees/")

        append_to_file ".gitignore", "\n# Claude Code worktrees.\n/.claude/worktrees/\n"
      end

      def instructions
        say "Run bin/worktree in a linked checkout. Customize setup and startup in #{Config::FILE}."
        say "Use the printed hostname for host-only cookies. For custom cookie keys, use Railtree.suffixed(:session_id)."
        say "Run bin/worktree doctor in a linked checkout. Subscribe workers to the queues returned by Railtree.queue_name."
        say Portless::INSTALLATION if options[:portless]
        if options[:database_strategy] != "fresh"
          say "Use local PostgreSQL and conventional Railtree names. Review seeds and cleanup callbacks before setup."
        elsif suggest_cloning?
          say "PostgreSQL detected. To start new worktrees with your existing development data, set database.strategy: clone in #{Config::FILE}."
        end
        say "Pruning requires local PostgreSQL and conventional Railtree names. Managed development roles are discovered automatically." if options[:prune]
      end

      private
        def validate_app_name!
          Config.new("name" => app_name)
        rescue Railtree::Error => error
          abort "Invalid --app-name. #{error.message}"
        end

        # Rails can report a Thor::Error with exit status zero. Fail before
        # writing either file so automated installers can retry with the default strategy.
        def validate_clone_adapter!
          abort "--database-strategy=#{options[:database_strategy]} requires PostgreSQL and Active Record." unless defined?(ActiveRecord::Railtie)

          primary = ActiveRecord::Base.configurations.configs_for(env_name: "development", name: "primary", include_hidden: true)
          adapter = primary&.adapter
          return if !adapter || adapter == "postgresql"

          abort "--database-strategy=#{options[:database_strategy]} requires PostgreSQL. The development primary uses #{adapter}. Run the installer with the default strategy."
        end

        # Use the resolved configuration only. Installation can precede db:create.
        def suggest_cloning?
          return false unless defined?(ActiveRecord::Railtie) && Rails.env.development?
          return false if Rails.application && Rails.application.config.railtree.before_database_drop

          configs = ActiveRecord::Base.configurations
          primary = configs.configs_for(env_name: "development", name: "primary")
          return false unless primary&.adapter == "postgresql"

          config = Config.load(destination_root)
          return false unless config.database.enabled? && !config.database.copy? && !config.setup.command
          return false if config.database.external.include?("primary") || primary.database != config.database_name("development")
          return false if configs.configs_for(include_hidden: true).any? do |db|
            db.env_name != "development" && db.database == primary.database
          end

          PostgreSQL::Client.local_endpoint(primary.configuration_hash)
          true
        rescue Error, Psych::Exception
          false
        end

        def install_template(source, destination)
          path = File.join(destination_root, destination)
          if File.exist?(path) || File.symlink?(path)
            say_status :preserve, destination, :blue
            return false
          end
          template source, destination
          true
        end

        def app_name
          options[:app_name] || File.basename(destination_root).downcase.gsub(/[^a-z0-9]+/, "_").gsub(/\A_+|_+\z/, "")
        end
    end
  end
end
