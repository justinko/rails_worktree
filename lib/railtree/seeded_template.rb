require "digest"
require "fileutils"
require "securerandom"
require_relative "core"
require_relative "databases"
require_relative "adapters/postgresql"
require_relative "template_fingerprint"

module Railtree
  # Sealed development primaries shared by fingerprint across linked checkouts.
  class SeededTemplate
    def self.prepare!(primary:, destination:, name:, seed_dependencies: [], template_max_age: nil,
      cache_size: Config::DEFAULT_CACHE_SIZE, seed_file: nil, artifacts: nil)
      unless primary&.env_name == "development" && primary.name == "primary" && destination
        raise Error, "Pass the development primary and its expected isolated destination"
      end
      seeded = {
        "dependencies" => seed_dependencies,
        "cache_size" => cache_size
      }
      seeded["max_age"] = template_max_age unless template_max_age.nil?
      seeded["seed_file"] = seed_file unless seed_file.nil?
      config = Config.new(Rails.root.to_s, "name" => name, "database" => { "strategy" => "seeded", "seeded" => seeded })
      new(config, artifacts:).run(primary:, destination:)
    end

    def initialize(config = Railtree.config, artifacts: nil)
      @settings = config
      @artifacts = artifacts
    end

    def run(operation = nil, primary: nil, destination: nil)
      DatabaseUrls.require_isolation!
      raise Error, "Seeded templates require a linked development checkout" unless Rails.env.development? && Railtree.current
      raise Error, "Expected database.strategy: seeded" unless @settings.database_strategy == "seeded"
      raise Error, "Unknown template operation" unless [ nil, "validate", "status", "refresh", "remove" ].include?(operation)
      @managed = primary.nil?
      @tree = Railtree.current
      @store = StateStore.new(@tree, @settings)
      @target = @managed ? Railtree.database("development") : destination
      @role = validate_primary!(primary, operation)
      @config = @role.configuration_hash
      @adapter = Adapters::PostgreSQL.new(@config)
      key = Digest::SHA256.hexdigest(File.join(@tree.common_dir, @settings.name))[0, 24]
      base = "railtree_template_#{key}"
      # Other branches may have populated slots beyond this branch's limit.
      @slots = (1..Config::MAX_CACHE_SIZE).map { |i| i == 1 ? base : "#{base}_#{i}" }
      @store.with_lock(@store.template_lock_path, "Cannot lock template") do
        prepare(operation)
      end
    end

    private
      def validate_primary!(primary, operation)
        configs = ActiveRecord::Base.configurations.configs_for(include_hidden: true)
        matches = configs.select { |db| db.env_name == "development" && db.name == "primary" }
        role = matches.first
        unless matches.one? && role.adapter == "postgresql" && role.database_tasks? && !role.replica? &&
            @target.is_a?(String) && @target.match?(/\A[a-z0-9_]{1,63}\z/) && role.database == @target &&
            !%w[postgres template0 template1].include?(@target) && !@target.start_with?("railtree_template_") &&
            @target != @settings.database("development") && (@managed || primary.configuration_hash == role.configuration_hash)
          raise Error, "Expected the isolated PostgreSQL development primary"
        end
        if configs.any? { |db| db != role && db.database == @target }
          raise Error, "Another configuration uses #{@target}"
        end
        Adapters::PostgreSQL.local_endpoint(role.configuration_hash)
        options = Rails.application.config.try(:railtree)
        if @managed && configs.any? { |db| db.env_name == "development" && db != role && db.database_tasks? && db.seeds? }
          raise Error, "Seeded templates require seeding only the development primary"
        end
        if (!operation || operation == "validate") && options&.before_database_drop && !options.prepare_primary_clone &&
            options.seeded_template_safe_to_copy != true
          raise Error, "Seeded copies with before_database_drop require prepare_primary_clone. " \
            "Set config.railtree.seeded_template_safe_to_copy = true only if seeds have no shared resource references."
        end
        role
      end

      def prepare(operation)
        if @managed && @settings.prune? && !operation
          @adapter.server = Databases.new(@tree.identity).register_setup
        end
        entries = @adapter.connect("postgres") do |db|
          if !operation && @adapter.database(db, @target)
            puts "Keeping existing #{@target}"
            return
          end
          return remove_all(db) if operation == "remove"
          @version = db.select_value("SHOW server_version_num")
          # PostgreSQL also accepts ordinary databases as the TEMPLATE source.
          # A seeded build must never inherit a checkout's private records.
          if (template = @config[:template])
            allowed = db.select_value("SELECT datistemplate FROM pg_database WHERE datname = #{db.quote(template)}")
            unless allowed && template != @settings.database("development") && template != @target
              raise Error, "Use a designated PostgreSQL template database for seeded setup"
            end
          end
          @slots.filter_map { |slot| @adapter.read_template_metadata(db, slot) }
        end
        @file = ActiveRecord::Tasks::DatabaseTasks.schema_dump_path(@role)
        unless @file && File.file?(@file) && @role.schema_format == :ruby
          raise Error, "Seeded templates require a Ruby schema dump"
        end
        if @settings.custom_template_seed_file? && !Rails.root.join(@settings.template_seed_file).file?
          raise Error, "Missing template seed file #{@settings.template_seed_file}. Set database.seeded.seed_file or create it for reusable records."
        end
        @digest = fingerprint
        match = entries.find { |entry| entry[:digest] == @digest }
        if match && match[:files] != !!@artifacts
          raise Error, "Unexpected artifact type for #{match[:name]}"
        end
        return if operation == "validate"

        state = if entries.empty?
          "missing"
        elsif !match
          "stale"
        elsif expired?(match)
          "expired"
        else
          "current"
        end
        capacity = @settings.template_cache_size
        occupancy = entries.size > capacity ? "#{entries.size} cached, limit #{capacity}" : "#{entries.size}/#{capacity} cached"
        puts "Seeded template is #{state} (#{occupancy})"
        return if operation == "status"

        @previous = match
        writable = @slots.first(capacity)
        candidates = entries.select { |entry| writable.include?(entry[:name]) }
        @previous = candidates.min_by { |entry| entry[:used] } if !match && candidates.size == capacity
        @name = @previous ? @previous[:name] : (writable - candidates.map { |entry| entry[:name] }).first
        @usage = entries.map { |entry| entry[:used] }.max.to_i + 1
        if operation == "refresh" || state != "current"
          timed("Built seeded template #{@name}") { stage(copy: false) }
        end
        return if operation == "refresh"

        timed("Copied #{@name} to #{@target}") { stage(copy: true) }
        @role
      end

      def timed(message)
        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        method = yield
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
        puts "#{message}#{" using #{method}" if method} in #{elapsed.round(3)}s"
      end

      def expired?(record)
        age = @settings.template_max_age
        return false unless age
        seconds = age.to_i * { "s" => 1, "m" => 60, "h" => 3600, "d" => 86400 }.fetch(age[-1])
        Time.now.to_i - record[:created] >= seconds
      end

      def fingerprint
        TemplateFingerprint.new(@settings, @role, @file).digest(@version, artifacts: !!@artifacts)
      end

      def write_generation(db, database, oid, created)
        @adapter.write_template_metadata(
          db, database,
          slot: @name, oid: oid, used: @usage,
          artifacts: !!@artifacts, created: created, digest: @digest
        )
      end

      def artifact_dir(oid, slot = @name)
        @store.artifact_dir(slot, @adapter.server, oid)
      end

      def remove_all(db)
        errors = []
        @slots.each do |slot|
          entry = @adapter.read_template_metadata(db, slot)
          remove(db, slot, entry) if entry
        rescue Error => error
          errors << error.message
        end
        raise Error, errors.join("\n") unless errors.empty?
      end

      def remove(db, name, record)
        oid = record.fetch(:oid)
        if record[:name]
          # A displaced database still carries its original slot's comment.
          raise Error, "Template changed: #{name}" unless @adapter.read_template_metadata(db, name, slot: record[:name]) == record
        else
          @adapter.verify_temporary!(db, name, oid)
        end
        db.drop_database(name)
        directory = artifact_dir(oid, record[:name] || @name)
        FileUtils.remove_entry(directory) if record[:files] && File.directory?(directory) && !File.symlink?(directory)
      end

      def stage(copy:)
        name = "railtree_stage_#{SecureRandom.hex(12)}"
        oid = method = nil
        @adapter.connect("postgres") do |db|
          Thread.handle_interrupt(Interrupt => :never) do
            if copy
              raise Error, "Template changed" unless @adapter.read_template_metadata(db, @name) == @previous
              method = @adapter.template_copy(db, @name, name)
              raise Error, "Template busy" unless method
            else
              db.create_database(name, @config.slice(*TemplateFingerprint::CREATION_OPTIONS))
            end
            oid = @adapter.database(db, name).fetch("oid")
          end
        end
        copy ? prepare_copy(name, oid) : build(name, oid)
        raise Error, "Inputs changed during setup" unless fingerprint == @digest
        @adapter.connect("postgres") do |db|
          @adapter.verify_temporary!(db, name, oid)
          raise Error, "Template changed during setup" unless @adapter.read_template_metadata(db, @name) == @previous
          Thread.handle_interrupt(Interrupt => :never) do
            if copy
              Registry.new(@tree, @settings).protect_primary_clone(@adapter.server) if @managed
              db.transaction do
                @adapter.rename_database(db, name, @target)
                # Count a new build once. A hit becomes recent only if the copy commits.
                write_generation(db, @name, @previous[:oid], @previous[:created]) if @previous[:used] != @usage
              end
              oid = nil
            else
              backup = publish(db, name, oid)
              oid = nil
              remove(db, backup, @previous) if @previous
              @previous = @adapter.read_template_metadata(db, @name)
            end
          end
        end
        method
      ensure
        @adapter.connect("postgres") { |db| remove(db, name, oid:, files: @captured == oid) } if oid
      end

      def publish(db, name, oid)
        backup = "railtree_previous_#{SecureRandom.hex(12)}"
        db.transaction do
          db.execute("ALTER DATABASE #{db.quote_table_name(name)} ALLOW_CONNECTIONS false")
          write_generation(db, name, oid, Time.now.to_i)
          @adapter.rename_database(db, @name, backup) if @previous
          @adapter.rename_database(db, name, @name)
        end
        backup
      end

      def build(name, oid)
        @adapter.with_primary_connection(name) do |db|
          actual = db.select_value("SELECT oid FROM pg_database WHERE datname = current_database()")
          raise Error, "Unexpected staging database" unless actual == oid
          ActiveRecord::Tasks::DatabaseTasks.load_schema(db.pool.db_config, :ruby, @file)
          metadata = db.pool.internal_metadata
          unless metadata[:environment] == "development" && db.pool.schema_migration.table_exists?
            raise Error, "Missing Rails schema metadata"
          end
          db.pool.migration_context.migrate
          if @settings.custom_template_seed_file?
            load Rails.root.join(@settings.template_seed_file)
          else
            ActiveRecord::Tasks::DatabaseTasks.load_seed
          end
          unless ActiveRecord::Base.connection_pool == db.pool && db.current_database == name && metadata[:environment] == "development"
            raise Error, "Seed changed database or environment"
          end
          if @artifacts
            directory = artifact_dir(oid)
            Thread.handle_interrupt(Interrupt => :never) do
              FileUtils.mkdir_p(File.dirname(directory))
              Dir.mkdir(directory, 0o700)
              @captured = oid
            end
            raise Error, "Template capture failed" if @artifacts.capture(db, directory) == false
          end
          metadata[:railtree_seeded] = @digest
        end
      end

      def prepare_copy(name, oid)
        @adapter.verify_environment!(name, oid, "development") do |metadata, db|
          raise Error, "Unexpected template contents" unless metadata[:railtree_seeded] == @digest
          if @artifacts
            directory = artifact_dir(@previous.fetch(:oid))
            unless File.directory?(directory) && !File.symlink?(directory) && @artifacts.restore(db, directory) != false
              raise Error, "Template restore failed"
            end
          end
          @adapter.mark_copy(metadata, db, @target, oid, @name, primary: true, seeded: true, app: @settings.name)
        end
      end
  end
end
