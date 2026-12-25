require "digest"
require "fileutils"
require "json"
require "securerandom"
require_relative "core"
require_relative "postgresql/workflow"
require_relative "postgresql/client"
require_relative "postgresql/copy_guard"
require_relative "postgresql/template_fingerprint"

module Railtree
  # Sealed development primaries shared by fingerprint across linked checkouts.
  class SeededTemplate
    TEMPLATE_SCHEMA_VERSION = 2

    Context = Data.define(:managed, :tree, :store, :target, :role, :db_config, :client, :slots)
    BuildPlan = Data.define(:version, :schema_file, :digest, :entries, :match, :state, :slot_name, :previous, :usage)

    def self.prepare!(primary:, destination:, name:, dependencies: [], max_age: nil,
      cache_size: Config::DEFAULT_CACHE_SIZE, seed_file: nil, artifacts: nil)
      unless primary&.env_name == "development" && primary.name == "primary" && destination
        raise Error, "Pass the development primary and its expected isolated destination"
      end
      seeded = {
        "dependencies" => dependencies,
        "cache_size" => cache_size
      }
      seeded["max_age"] = max_age unless max_age.nil?
      seeded["seed_file"] = seed_file unless seed_file.nil?
      config = Config.new("name" => name, "database" => { "strategy" => "seeded", "seeded" => seeded })
      new(config, artifacts:).setup(primary:, destination:)
    end

    def initialize(config = Railtree.config, artifacts: nil)
      @settings = config
      @artifacts = artifacts
    end

    def setup(primary: nil, destination: nil)
      execute(:setup, primary:, destination:)
    end

    def validate
      execute(:validate)
    end

    def status
      execute(:status)
    end

    def refresh
      execute(:refresh)
    end

    def remove
      execute(:remove)
    end

    private
      def seeded_config
        @settings.database.seeded
      end

      def execute(operation, primary: nil, destination: nil)
        DatabaseUrls.require_isolation!
        raise Error, "Seeded templates require a linked development checkout" unless Rails.env.development? && Railtree.current
        raise Error, "Expected database.strategy: seeded" unless @settings.database.seeded?

        context = build_context(operation, primary:, destination:)
        context.store.with_lock(context.store.template_lock_path, "Cannot lock template") do
          dispatch(operation, context)
        end
      end

      def build_context(operation, primary:, destination:)
        managed = primary.nil?
        tree = Railtree.current
        store = StateStore.new(tree, @settings)
        target = managed ? Railtree.database("development") : destination
        role = validate_primary!(primary, target, managed:, operation:)
        db_config = role.configuration_hash
        client = PostgreSQL::Client.new(db_config)
        key = Digest::SHA256.hexdigest(File.join(tree.common_dir, @settings.name))[0, 24]
        base = "railtree_template_#{key}"
        # Other branches may have populated slots beyond this branch's limit.
        slots = (1..Config::MAX_CACHE_SIZE).map { |i| i == 1 ? base : "#{base}_#{i}" }.freeze

        Context.new(managed:, tree:, store:, target:, role:, db_config:, client:, slots:)
      end

      def validate_primary!(primary, target, managed:, operation:)
        configs = ActiveRecord::Base.configurations.configs_for(include_hidden: true)
        matches = configs.select { |db| db.env_name == "development" && db.name == "primary" }
        role = matches.first
        unless matches.one? && role.adapter == "postgresql" && role.database_tasks? && !role.replica? &&
            target.is_a?(String) && target.match?(/\A[a-z0-9_]{1,63}\z/) && role.database == target &&
            !%w[postgres template0 template1].include?(target) && !target.start_with?("railtree_template_") &&
            target != @settings.database_name("development") && (managed || primary.configuration_hash == role.configuration_hash)
          raise Error, "Expected the isolated PostgreSQL development primary"
        end
        if configs.any? { |db| db != role && db.database == target }
          raise Error, "Another configuration uses #{target}"
        end
        PostgreSQL::Client.local_endpoint(role.configuration_hash)
        options = Rails.application.config.try(:railtree)
        if managed && configs.any? { |db| db.env_name == "development" && db != role && db.database_tasks? && db.seeds? }
          raise Error, "Seeded templates require seeding only the development primary"
        end
        if %i[setup validate].include?(operation) && options&.before_database_drop && !options.prepare_primary_clone &&
            options.seeded_template_safe_to_copy != true
          raise Error, "Seeded copies with before_database_drop require prepare_primary_clone. " \
            "Set config.railtree.seeded_template_safe_to_copy = true only if seeds have no shared resource references."
        end
        role
      end

      def dispatch(operation, context)
        if context.managed && @settings.database.prune? && operation == :setup
          context.client.server = PostgreSQL::Cleaner.new(context.tree.identity).register_setup
        end

        version = nil
        entries = context.client.connect("postgres") do |db|
          if operation == :setup && context.client.database(db, context.target)
            puts "Keeping existing #{context.target}"
            return
          end
          return remove_all(context, db) if operation == :remove

          version = db.select_value("SHOW server_version_num")
          # PostgreSQL also accepts ordinary databases as the TEMPLATE source.
          # A seeded build must never inherit a checkout's private records.
          if (template = context.db_config[:template])
            allowed = db.select_value("SELECT datistemplate FROM pg_database WHERE datname = #{db.quote(template)}")
            unless allowed && template != @settings.database_name("development") && template != context.target
              raise Error, "Use a designated PostgreSQL template database for seeded setup"
            end
          end
          context.slots.filter_map { |slot| read_metadata(context.client, db, slot) }
        end

        plan = build_plan(context, version, entries)
        return if operation == :validate

        capacity = seeded_config.cache_size
        occupancy = entries.size > capacity ? "#{entries.size} cached, limit #{capacity}" : "#{entries.size}/#{capacity} cached"
        puts "Seeded template is #{plan.state} (#{occupancy})"
        return if operation == :status

        if operation == :refresh || plan.state != "current"
          published = nil
          timed("Built seeded template #{plan.slot_name}") do
            published = stage_build(context, plan)
            nil
          end
          plan = plan.with(previous: published)
        end
        return if operation == :refresh

        timed("Copied #{plan.slot_name} to #{context.target}") { stage_copy(context, plan) }
        context.role
      end

      def build_plan(context, version, entries)
        schema_file = ActiveRecord::Tasks::DatabaseTasks.schema_dump_path(context.role)
        unless schema_file && File.file?(schema_file) && context.role.schema_format == :ruby
          raise Error, "Seeded templates require a Ruby schema dump"
        end
        if seeded_config.custom_seed_file? && !Rails.root.join(seeded_config.seed_file).file?
          raise Error, "Missing template seed file #{seeded_config.seed_file}. Set database.seeded.seed_file or create it for reusable records."
        end

        digest = fingerprint(context.role, schema_file, version)
        match = entries.find { |entry| entry[:digest] == digest }
        if match && match[:files] != !!@artifacts
          raise Error, "Unexpected artifact type for #{match[:name]}"
        end

        state = if entries.empty?
          "missing"
        elsif !match
          "stale"
        elsif expired?(match)
          "expired"
        else
          "current"
        end

        capacity = seeded_config.cache_size
        writable = context.slots.first(capacity)
        candidates = entries.select { |entry| writable.include?(entry[:name]) }
        previous = match || (candidates.min_by { |entry| entry[:used] } if candidates.size == capacity)
        slot_name = previous ? previous[:name] : (writable - candidates.map { |entry| entry[:name] }).first
        usage = entries.map { |entry| entry[:used] }.max.to_i + 1

        BuildPlan.new(version:, schema_file:, digest:, entries:, match:, state:, slot_name:, previous:, usage:)
      end

      def timed(message)
        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        method = yield
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
        puts "#{message}#{" using #{method}" if method} in #{elapsed.round(3)}s"
      end

      def expired?(record)
        seconds = seeded_config.max_age_seconds
        return false unless seconds
        Time.now.to_i - record[:created] >= seconds
      end

      def fingerprint(role, schema_file, version)
        PostgreSQL::TemplateFingerprint.new(seeded_config, role, schema_file)
          .digest(version, artifacts: !!@artifacts)
      end

      def artifact_dir(context, oid, slot)
        context.store.artifact_dir(slot, context.client.server, oid)
      end

      def remove_all(context, db)
        errors = []
        context.slots.each do |slot|
          entry = read_metadata(context.client, db, slot)
          remove_database(context, db, slot, entry) if entry
        rescue Error => error
          errors << error.message
        end
        raise Error, errors.join("\n") unless errors.empty?
      end

      def remove_database(context, db, name, record, fallback_slot: nil)
        oid = record.fetch(:oid)
        if record[:name]
          # A displaced database still carries its original slot's comment.
          raise Error, "Template changed: #{name}" unless read_metadata(context.client, db, name, slot: record[:name]) == record
        else
          context.client.verify_temporary!(db, name, oid)
        end
        db.drop_database(name)
        directory = artifact_dir(context, oid, record[:name] || fallback_slot)
        FileUtils.remove_entry(directory) if record[:files] && File.directory?(directory) && !File.symlink?(directory)
      end

      def stage_build(context, plan)
        name = "railtree_stage_#{SecureRandom.hex(12)}"
        oid = captured_oid = nil
        context.client.connect("postgres") do |db|
          Thread.handle_interrupt(Interrupt => :never) do
            db.create_database(name, context.db_config.slice(*PostgreSQL::TemplateFingerprint::CREATION_OPTIONS))
            oid = context.client.database(db, name).fetch("oid")
          end
        end

        build_database(context, plan, name, oid) { captured_oid = oid }
        raise Error, "Inputs changed during setup" unless fingerprint(context.role, plan.schema_file, plan.version) == plan.digest

        published = nil
        context.client.connect("postgres") do |db|
          context.client.verify_temporary!(db, name, oid)
          raise Error, "Template changed during setup" unless read_metadata(context.client, db, plan.slot_name) == plan.previous
          Thread.handle_interrupt(Interrupt => :never) do
            backup = publish(context, plan, db, name, oid)
            oid = nil
            remove_database(context, db, backup, plan.previous) if plan.previous
            published = read_metadata(context.client, db, plan.slot_name)
          end
        end
        published
      ensure
        if oid
          context.client.connect("postgres") do |db|
            remove_database(context, db, name, { oid:, files: captured_oid == oid }, fallback_slot: plan.slot_name)
          end
        end
      end

      def stage_copy(context, plan)
        name = "railtree_stage_#{SecureRandom.hex(12)}"
        oid = method = nil
        context.client.connect("postgres") do |db|
          Thread.handle_interrupt(Interrupt => :never) do
            raise Error, "Template changed" unless read_metadata(context.client, db, plan.slot_name) == plan.previous
            method = context.client.template_copy(db, plan.slot_name, name)
            raise Error, "Template busy" unless method
            oid = context.client.database(db, name).fetch("oid")
          end
        end

        prepare_copy(context, plan, name, oid)
        raise Error, "Inputs changed during setup" unless fingerprint(context.role, plan.schema_file, plan.version) == plan.digest

        context.client.connect("postgres") do |db|
          context.client.verify_temporary!(db, name, oid)
          raise Error, "Template changed during setup" unless read_metadata(context.client, db, plan.slot_name) == plan.previous
          Thread.handle_interrupt(Interrupt => :never) do
            Registry.new(context.tree, @settings).protect_primary_clone(context.client.server) if context.managed
            db.transaction do
              context.client.rename_database(db, name, context.target)
              # Count a new build once. A hit becomes recent only if the copy commits.
              if plan.previous[:used] != plan.usage
                write_metadata(context.client, db, plan.slot_name,
                  slot: plan.slot_name, oid: plan.previous[:oid], used: plan.usage,
                  created: plan.previous[:created], digest: plan.digest)
              end
            end
            oid = nil
          end
        end
        method
      ensure
        if oid
          context.client.connect("postgres") do |db|
            remove_database(context, db, name, { oid:, files: false }, fallback_slot: plan.slot_name)
          end
        end
      end

      def publish(context, plan, db, name, oid)
        backup = "railtree_previous_#{SecureRandom.hex(12)}"
        db.transaction do
          db.execute("ALTER DATABASE #{db.quote_table_name(name)} ALLOW_CONNECTIONS false")
          write_metadata(context.client, db, name,
            slot: plan.slot_name, oid:, used: plan.usage,
            created: Time.now.to_i, digest: plan.digest)
          context.client.rename_database(db, plan.slot_name, backup) if plan.previous
          context.client.rename_database(db, name, plan.slot_name)
        end
        backup
      end

      def build_database(context, plan, name, oid)
        context.client.with_primary_connection(name) do |db|
          actual = db.select_value("SELECT oid FROM pg_database WHERE datname = current_database()")
          raise Error, "Unexpected staging database" unless actual == oid
          ActiveRecord::Tasks::DatabaseTasks.load_schema(db.pool.db_config, :ruby, plan.schema_file)
          metadata = db.pool.internal_metadata
          unless metadata[:environment] == "development" && db.pool.schema_migration.table_exists?
            raise Error, "Missing Rails schema metadata"
          end
          db.pool.migration_context.migrate
          if seeded_config.custom_seed_file?
            load Rails.root.join(seeded_config.seed_file)
          else
            ActiveRecord::Tasks::DatabaseTasks.load_seed
          end
          unless ActiveRecord::Base.connection_pool == db.pool && db.current_database == name && metadata[:environment] == "development"
            raise Error, "Seed changed database or environment"
          end
          if @artifacts
            directory = artifact_dir(context, oid, plan.slot_name)
            Thread.handle_interrupt(Interrupt => :never) do
              FileUtils.mkdir_p(File.dirname(directory))
              Dir.mkdir(directory, 0o700)
              yield
            end
            raise Error, "Template capture failed" if @artifacts.capture(db, directory) == false
          end
          metadata[:railtree_seeded] = plan.digest
        end
      end

      def prepare_copy(context, plan, name, oid)
        context.client.verify_environment!(name, oid, "development") do |metadata, db|
          raise Error, "Unexpected template contents" unless metadata[:railtree_seeded] == plan.digest
          if @artifacts
            directory = artifact_dir(context, plan.previous.fetch(:oid), plan.slot_name)
            unless File.directory?(directory) && !File.symlink?(directory) && @artifacts.restore(db, directory) != false
              raise Error, "Template restore failed"
            end
          end
          PostgreSQL::CopyGuard.mark_copy!(
            metadata, db,
            target: context.target, oid:, source: plan.slot_name,
            primary: true, seeded: true, app: @settings.name
          )
        end
      end

      def write_metadata(client, connection, database_name, slot:, oid:, used:, created:, digest:)
        payload = JSON.generate({
          "railtree_template" => TEMPLATE_SCHEMA_VERSION,
          "server" => client.server,
          "slot" => slot,
          "oid" => oid,
          "used" => used,
          "artifacts" => !!@artifacts,
          "created" => created,
          "digest" => digest
        })
        connection.execute("COMMENT ON DATABASE #{connection.quote_table_name(database_name)} IS #{connection.quote(payload)}")
      end

      def read_metadata(client, connection, name, slot: name)
        row = client.database(connection, name)
        return nil unless row
        oid = row.fetch("oid")
        raw = connection.select_value(<<~SQL)
          SELECT shobj_description(oid, 'pg_database') FROM pg_database
          WHERE oid = #{connection.quote(oid)} AND datname = #{connection.quote(name)} AND NOT datallowconn AND NOT datistemplate
        SQL
        parsed = parse_metadata(raw)
        valid = parsed &&
          parsed["railtree_template"] == TEMPLATE_SCHEMA_VERSION &&
          parsed["server"] == client.server &&
          parsed["slot"] == slot &&
          parsed["oid"] == oid &&
          parsed["used"].is_a?(Integer) && parsed["used"].positive? &&
          (parsed["artifacts"] == true || parsed["artifacts"] == false) &&
          parsed["created"].is_a?(Integer) && parsed["created"] >= 0 &&
          parsed["digest"].is_a?(String) && /\A[0-9a-f]{64}\z/.match?(parsed["digest"]) &&
          row["sessions"].zero?
        raise Error, "Refusing unverified template #{name}" unless valid

        {
          name: slot,
          oid:,
          files: parsed["artifacts"],
          used: parsed["used"],
          created: parsed["created"],
          digest: parsed["digest"]
        }
      end

      def parse_metadata(raw)
        return nil unless raw.is_a?(String)
        data = JSON.parse(raw)
        data if data.is_a?(Hash)
      rescue JSON::ParserError
        nil
      end
  end
end
