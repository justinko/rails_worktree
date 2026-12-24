require_relative "../railtree"
require_relative "postgresql_copy"
require_relative "template_fingerprint"

module Railtree
  # Sealed development primaries shared by fingerprint across linked checkouts.
  class SeededTemplate
    include PostgreSQLCopy

    def self.prepare!(primary:, destination:, name:, seed_dependencies: [], template_max_age: nil, artifacts: nil)
      unless primary&.env_name == "development" && primary.name == "primary" && destination
        raise Error, "Pass the development primary and its expected isolated destination"
      end
      config = Config.new(Rails.root.to_s, "name" => name, "database_strategy" => "seeded",
        "seed_dependencies" => seed_dependencies, "template_max_age" => template_max_age)
      new(config, artifacts:).run(primary:, destination:)
    end

    def initialize(config = Railtree.config, artifacts: nil)
      @settings = config
      @artifacts = artifacts
    end

    def run(operation = nil, primary: nil, destination: nil)
      DatabaseUrls.require_isolation!
      raise Error, "Seeded templates require a linked development checkout" unless Rails.env.development? && Railtree.current
      raise Error, "Expected database_strategy: seeded" unless @settings.database_strategy == "seeded"
      raise Error, "Unknown template operation" unless [nil, "validate", "status", "refresh", "remove"].include?(operation)
      @managed = primary.nil?
      @tree = Railtree.current
      @directory = @tree.common_dir
      @target = @managed ? Railtree.database("development") : destination
      @role = validate_primary!(primary, operation)
      @config = @role.configuration_hash
      key = Digest::SHA256.hexdigest(File.join(@directory, @settings.name))[0, 24]
      base = "railtree_template_#{key}"
      @slots = [base, "#{base}_2", "#{base}_3"]
      original = ActiveRecord::Base.connection_db_config
      File.open(File.join(@directory, "#{base}.lock"), "a") do |lock|
        raise Error, "Cannot lock template" unless lock.flock(File::LOCK_EX)
        prepare(operation)
      end
    ensure
      ActiveRecord::Base.establish_connection(original) if original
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
        local_endpoint(role.configuration_hash)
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
        @server = Databases.new(@tree.identity).register_setup if @managed && @settings.prune? && !operation
        entries = connect("postgres") do |db|
          if !operation && database(db, @target)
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
          @slots.filter_map { |slot| generation(db, slot) }
        end
        @file = ActiveRecord::Tasks::DatabaseTasks.schema_dump_path(@role)
        unless @file && File.file?(@file) && @role.schema_format == :ruby
          raise Error, "Seeded templates require a Ruby schema dump"
        end
        if @settings.seed? && !Rails.root.join("db/railtree_seeds.rb").file?
          raise Error, "seed: true requires db/railtree_seeds.rb for reusable records"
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
        puts "Seeded template is #{state} (#{entries.size}/#{@slots.size} cached)"
        return if operation == "status"

        @previous = match
        @previous = entries.min_by { |entry| entry[:used] } if !match && entries.size == @slots.size
        @name = @previous ? @previous[:name] : (@slots - entries.map { |entry| entry[:name] }).first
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
        tag = ["railtree-seeded-v2", @server, @name, oid, @usage, @artifacts ? "files" : "rows", created, @digest].join(":")
        db.execute("COMMENT ON DATABASE #{db.quote_table_name(database)} IS #{db.quote(tag)}")
      end

      def generation(db, name = @name, slot: name)
        row = database(db, name)
        return unless row
        oid = row.fetch("oid")
        tag = db.select_value(<<~SQL)
          SELECT shobj_description(oid, 'pg_database') FROM pg_database
          WHERE oid = #{db.quote(oid)} AND datname = #{db.quote(name)} AND NOT datallowconn AND NOT datistemplate
        SQL
        identity = Regexp.escape("#{@server}:#{slot}:#{oid}")
        case tag
        when /\Arailtree-seeded-v2:#{identity}:([1-9]\d*):(.+)\z/
          used, data = $1.to_i, $2
        when /\Arailtree-seeded-v1:#{identity}:(.+)\z/
          # The original single template predates usage tracking.
          used, data = 0, $1 if slot == @slots.first
        end
        match = /\A(files|rows):(\d+):([0-9a-f]{64})\z/.match(data)
        raise Error, "Refusing unverified template #{name}" unless used && match && row["sessions"].zero?
        { name: slot, oid:, files: match[1] == "files", used:, created: match[2].to_i, digest: match[3] }
      end

      def artifact_dir(oid, slot = @name)
        File.join(@directory, "#{slot}-#{@server}-#{oid}")
      end

      def remove_all(db)
        errors = []
        @slots.each do |slot|
          entry = generation(db, slot)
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
          raise Error, "Template changed: #{name}" unless generation(db, name, slot: record[:name]) == record
        else
          verify_temporary!(db, name, oid)
        end
        db.drop_database(name)
        directory = artifact_dir(oid, record[:name] || @name)
        FileUtils.remove_entry(directory) if record[:files] && File.directory?(directory) && !File.symlink?(directory)
      end

      def stage(copy:)
        name = "railtree_stage_#{SecureRandom.hex(12)}"
        oid = method = nil
        connect("postgres") do |db|
          Thread.handle_interrupt(Interrupt => :never) do
            if copy
              raise Error, "Template changed" unless generation(db) == @previous
              method = template_copy(db, @name, name)
              raise Error, "Template busy" unless method
            else
              db.create_database(name, @config.slice(*TemplateFingerprint::CREATION_OPTIONS))
            end
            oid = database(db, name).fetch("oid")
          end
        end
        copy ? prepare_copy(name, oid) : build(name, oid)
        raise Error, "Inputs changed during setup" unless fingerprint == @digest
        connect("postgres") do |db|
          verify_temporary!(db, name, oid)
          raise Error, "Template changed during setup" unless generation(db) == @previous
          Thread.handle_interrupt(Interrupt => :never) do
            if copy
              Registry.new(@tree, @settings).protect_primary_clone(@server) if @managed
              db.transaction do
                rename(db, name, @target)
                # Count a new build once. A hit becomes recent only if the copy commits.
                write_generation(db, @name, @previous[:oid], @previous[:created]) if @previous[:used] != @usage
              end
              oid = nil
            else
              backup = publish(db, name, oid)
              oid = nil
              remove(db, backup, @previous) if @previous
              @previous = generation(db)
            end
          end
        end
        method
      ensure
        connect("postgres") { |db| remove(db, name, oid:, files: @captured == oid) } if oid
      end

      def rename(db, source, target)
        db.execute("ALTER DATABASE #{db.quote_table_name(source)} RENAME TO #{db.quote_table_name(target)}")
      end

      def publish(db, name, oid)
        backup = "railtree_previous_#{SecureRandom.hex(12)}"
        db.transaction do
          db.execute("ALTER DATABASE #{db.quote_table_name(name)} ALLOW_CONNECTIONS false")
          write_generation(db, name, oid, Time.now.to_i)
          rename(db, @name, backup) if @previous
          rename(db, name, @name)
        end
        backup
      end

      def build(name, oid)
        connect(name) do |db|
          actual = db.select_value("SELECT oid FROM pg_database WHERE datname = current_database()")
          raise Error, "Unexpected staging database" unless actual == oid
          ActiveRecord::Tasks::DatabaseTasks.load_schema(db.pool.db_config, :ruby, @file)
          metadata = db.pool.internal_metadata
          unless metadata[:environment] == "development" && db.pool.schema_migration.table_exists?
            raise Error, "Missing Rails schema metadata"
          end
          db.pool.migration_context.migrate
          if @settings.seed?
            load Rails.root.join("db/railtree_seeds.rb")
          else
            ActiveRecord::Tasks::DatabaseTasks.load_seed
          end
          unless ActiveRecord::Base.connection_pool == db.pool && db.current_database == name && metadata[:environment] == "development"
            raise Error, "Seed changed database or environment"
          end
          if @artifacts
            directory = artifact_dir(oid)
            Thread.handle_interrupt(Interrupt => :never) do
              Dir.mkdir(directory, 0700)
              @captured = oid
            end
            raise Error, "Template capture failed" if @artifacts.capture(db, directory) == false
          end
          metadata[:railtree_seeded] = @digest
        end
      end

      def prepare_copy(name, oid)
        verify_environment!(name, oid, "development") do |metadata, db|
          raise Error, "Unexpected template contents" unless metadata[:railtree_seeded] == @digest
          if @artifacts
            directory = artifact_dir(@previous.fetch(:oid))
            unless File.directory?(directory) && !File.symlink?(directory) && @artifacts.restore(db, directory) != false
              raise Error, "Template restore failed"
            end
          end
          mark_copy(metadata, db, @target, oid, @name, primary: true, seeded: true)
        end
      end
  end
end
