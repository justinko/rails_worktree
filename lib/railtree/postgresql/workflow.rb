require "fileutils"
require_relative "cleaner"

module Railtree
  module PostgreSQL
    # Orchestrates PostgreSQL development setup, pre-setup, copy resets, and
    # verified cleanup inside the application's Rails process.
    module Workflow
      module_function

      def development_roles
        Cleaner.development_roles
      end

      def track_setup(task)
        Cleaner.new(Railtree.identity, roles: development_roles).track_setup(task)
      end

      # Single-boot pre-setup used before bin/setup --skip-server (combines
      # orphan/replacement pruning + copy reset + clone/seeded preparation).
      def pre_setup!(reset: false)
        DatabaseUrls.require_isolation!
        raise Error, "Setup requires a linked development checkout" unless Rails.env.development? && Railtree.current

        db = Railtree.config.database
        if reset && (db.copy? || Registry.new(Railtree.current, Railtree.config).copied_primary?)
          reset!
          return false # Rails only needs to prepare the replacement databases.
        end

        prepare_cleanup! if db.prune?
        prepare_copy! if db.copy?
        reset
      end

      # Single-boot development setup when Railtree owns database preparation
      # (no custom setup.command and no bin/setup --skip-server).
      def setup!(reset: false)
        reset = pre_setup!(reset:)
        task_name = reset ? "db:reset" : "db:prepare"
        task = Rake::Task[task_name]
        db = Railtree.config.database
        if db.prune? || db.copy?
          cleaner = Cleaner.new(Railtree.identity, roles: development_roles)
          before = cleaner.prepare_metadata_tracking
        end
        task.invoke
        cleaner&.initialize_created_metadata(before) if before
        Rake::Task["db:seed"].invoke if Railtree.config.setup.seed? && !reset
      end

      def prepare_copy!
        if Railtree.config.database.clone?
          require_relative "cloner"
          Cloner.new.run
        else
          require_relative "../seeded_template"
          SeededTemplate.new.setup
        end
      end

      def prepare_cleanup!
        registry = Registry.new(Railtree.current, Railtree.config)
        return if registry.candidates("prepare").empty?

        run_cleanup("prepare")
      rescue Error => error
        if registry.candidates("prepare").include?(Railtree.current.root)
          raise Error, "Previous checkout cleanup failed. Resolve the problem and retry bin/worktree."
        end
        warn "Orphan cleanup failed (#{error.message}). Retry bin/worktree prune."
      end

      def reset!
        DatabaseUrls.require_isolation!
        raise Error, "Reset requires a linked development checkout" unless Rails.env.development? && Railtree.current

        configs = ActiveRecord::Base.configurations
        roles = development_roles
        unless configs.configs_for(env_name: "test").reject { |db| Railtree.config.database.external_role?(db) }.map(&:name) == [ "primary" ]
          raise Error, "Copy strategy resets require a single test primary"
        end

        # Check every selected source before any cleanup, even when the
        # destination exists and ordinary setup would simply keep it.
        db = Railtree.config.database
        if db.seeded?
          require_relative "../seeded_template"
          SeededTemplate.new.validate
        elsif db.clone?
          require_relative "cloner"
          return Cloner.new.reset { drop_for_reset!(roles) }
        end
        drop_for_reset!(roles)
        prepare_copy! if db.copy?
      end

      def run_cleanup(action, dry_run: false)
        raise Error, "Worktree cleanup requires development" unless Rails.env.development?

        registry = Registry.new(GitWorktree.new(Rails.root), Railtree.config)
        registry.cleanup(action, dry_run:) do |entry, verify|
          identity = entry.fetch("identity")
          unless entry["server"]
            raise Error, "No recorded PostgreSQL server for #{identity}. Cannot verify whether its databases are already absent. " \
              "Run bin/worktree setup with database.prune enabled in the original checkout, or review the orphan manually if it is gone."
          end
          cleaner = Cleaner.new(identity, roles: entry.fetch("databases"), server: entry.fetch("server"))
          cleaner.drop!(cloned_primary: Registry.primary_clone?(entry), dry_run:, &verify)
        end
      end

      # Clean runner entrypoint used by bin/worktree cleanup subprocesses.
      def cli_cleanup!(action, dry_run: false)
        run_cleanup(action, dry_run:)
      rescue Error => error
        abort error.message
      end

      def drop_for_reset!(roles)
        run_cleanup("prepare") if Railtree.config.database.prune?
        store = StateStore.new(Railtree.current, Railtree.config)
        FileUtils.rm_f(store.setup_marker_path)
        Registry.new(Railtree.current, Railtree.config).reset do |entry, verify|
          cleaner = Cleaner.new(Railtree.identity, roles:, server: entry["server"])
          cleaner.drop!(cloned_primary: Registry.primary_clone?(entry), reset: true, &verify)
        end
      end
      private_class_method :drop_for_reset!
    end
  end
end
