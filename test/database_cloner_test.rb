require "test_helper"
require "railtree/registry"
require "timeout"
require_relative "support/postgresql"

class DatabaseClonerTest < Minitest::Test
  include RepositoryFixture
  include PostgreSQL

  def setup
    super
    @source = database("development", nil)
    @target = database("development")
    enable_cloning
  end

  def test_selected_roles_are_copied_once_before_migrations_and_can_be_archived
    enable_cloning(%w[primary queue])
    create(@source, token: "main")
    create(database("development_queue", nil), token: "jobs")
    create(database("development_cable", nil), token: "ignored")
    File.write(File.join(@linked, "db/migrate/20260101000000_create_widgets.rb"), <<~MIGRATION)
      class CreateWidgets < ActiveRecord::Migration[8.0]
        def change
          create_table :widgets
        end
      end
    MIGRATION
    output = run_ok(@linked, "setup")
    clone_supported = @admin.exec("SELECT 1 FROM pg_settings WHERE name = 'file_copy_method' AND 'clone' = ANY(enumvals)").ntuples == 1
    if clone_supported
      assert_match(/FILE_COPY \(clone\)|ordinary template copy \(filesystem cloning unsupported\)/, output)
    else
      assert_includes output, "ordinary template copy"
    end
    assert_equal "main", token(@target)
    assert_equal "jobs", token(database("development_queue"))
    refute table?(database("development_cable"), "resources")
    assert_equal "0", connection(database("test")) { |db| db.exec("SELECT count(*) FROM resources").getvalue(0, 0) }
    assert table?(@target, "widgets")
    refute table?(@source, "widgets")
    connection(@target) { |db| db.exec("UPDATE resources SET token = 'edited'") }
    assert_includes run_ok(@linked, "setup"), "Keeping existing #{@target}"
    assert_equal "edited", token(@target)
    assert_equal "main", token(@source)
    run_ok(@linked, "archive")
    refute_includes names, @target
    assert_equal "main", token(@source)
  end

  def test_busy_source_uses_live_dump_without_pruning
    enable_cloning(prune: false, on_busy: "dump")
    create(@source, token: "busy")
    PG.connect(host: @socket, hostaddr: "", user: "rw_test", port: 5432, dbname: @source, application_name: "main console") do |client|
      output = run_ok(@linked, "hook")
      assert_includes output, "active connections (main console)"
      assert_includes output, "pg_dump/pg_restore"
      assert_equal "busy", token(@target)
      assert_equal "busy", client.exec("SELECT token FROM resources").getvalue(0, 0)
    end
    assert_empty run_ok(@linked, "hook")
  end

  def test_clone_on_busy_fail_lists_sessions_keeps_existing_and_guards_reset
    enable_cloning
    create(@source, token: "busy")
    PG.connect(host: @socket, hostaddr: "", user: "rw_test", port: 5432, dbname: @source, application_name: "puma") do
      PG.connect(host: @socket, hostaddr: "", user: "rw_test", port: 5432, dbname: @source, application_name: "main console") do
        assert_failure(/#{@source} is in use by main console, puma.*database\.clone\.on_busy: dump/)
      end
    end
    refute_includes names, @target
    assert_empty names.grep(/\Arailtree_clone_/)

    env = { "PREPARE_CLONE" => "yes", "CALLBACK" => "yes" }
    assert_includes run_ok(@linked, "setup", env:), "Copied #{@source}"
    assert_equal "detached", token(@target)

    # An existing destination is kept even while the source is busy, while reset refuses before dropping.
    PG.connect(host: @socket, hostaddr: "", user: "rw_test", port: 5432, dbname: @source, application_name: "main console") do
      assert_includes run_ok(@linked, "setup", env:), "Keeping existing #{@target}"
      out, status = run_app(@linked, "reset", env:)
      refute status.success?, out
      assert_match(/#{@source} is in use by main console/, out)
    end
    assert_includes names, @target
    assert_equal "detached", token(@target)
    refute_includes File.read(@events), "detached"

    run_ok(@linked, "reset", env:)
    assert_equal "detached", token(@target)
    assert_includes File.read(@events), "detached"
  end

  def test_reused_path_defers_cleanup_until_the_clone_reset_is_ready
    register_linked
    create(@target, token: "previous")
    create(@source, token: "main")
    original = File.read(@store.registry_path)
    remove_linked
    git(@main, "worktree", "add", "--detach", @linked)
    write_app(@linked)
    env = { "CALLBACK" => "yes", "PREPARE_CLONE" => "yes" }

    connection(@source) do
      output, status = run_app(@linked, "reset", "--strategy=clone", env:)
      refute status.success?, output
      assert_includes output, "is in use"
    end
    refute File.exist?(@events)
    assert_equal "previous", token(@target)
    assert_equal original, File.read(@store.registry_path)

    output, status = run_app(@linked, "setup", "--reset", "--strategy=clone", env: env.merge("PREPARE_CLONE" => "fail"))
    refute status.success?, output
    assert_includes output, "preparation failed"
    refute File.exist?(@events)
    assert_equal "previous", token(@target)
    assert_equal original, File.read(@store.registry_path)
    assert_empty names.grep(/\Arailtree_clone_/)

    run_ok(@linked, "reset", "--strategy=clone", env:)
    assert_equal "previous\nsetup\n", File.read(@events)
    assert_equal "detached", token(@target)
    assert_equal "main", token(@source)
  end

  def test_clone_on_busy_fail_checks_all_missing_roles_before_copying
    enable_cloning(%w[primary queue], prune: false)
    queue = database("development_queue", nil)
    create(@source, token: "main")
    create(queue, token: "jobs")

    PG.connect(host: @socket, hostaddr: "", user: "rw_test", port: 5432, dbname: queue, application_name: "job worker") do
      assert_failure(/#{queue} is in use by job worker/)
    end
    refute_includes names, @target
    refute_includes names, database("development_queue")
    assert_empty names.grep(/\Arailtree_clone_/)

    run_ok(@linked, "setup")
    assert_equal "main", token(@target)
    assert_equal "jobs", token(database("development_queue"))
  end

  def test_autovacuum_worker_does_not_block_template_copy_verification_or_archive
    @admin.close
    @socket = PostgreSQL.start_cluster(options: "-c autovacuum_naptime=1s")
    @admin = connection("postgres")
    write_app(@main)
    write_app(@linked)
    enable_cloning

    create(@source, token: "main")
    start_autovacuum(@source)

    output = run_ok(@linked, "setup")
    refute_includes output, "pg_dump/pg_restore"
    assert_match(/FILE_COPY \(clone\)|ordinary template copy/, output)
    assert_equal "main", token(@target)

    start_autovacuum(@target)
    target_oid = @admin.exec_params("SELECT oid FROM pg_catalog.pg_database WHERE datname = $1", [ @target ]).getvalue(0, 0).to_i
    script = <<~RUBY
      require "railtree/postgresql/client"
      client = Railtree::PostgreSQL::Client.new(ActiveRecord::Base.connection_db_config.configuration_hash)
      client.connect("postgres") do |db|
        client.verify_temporary!(db, #{@target.inspect}, #{target_oid})
      end
    RUBY
    run_ok(@linked, "runner", script, script: "bin/rails")
    assert autovacuum_active?(@target), "expected autovacuum worker to remain active for archive check"
    run_ok(@linked, "archive")
    refute_includes names, @target
    assert_equal "main", token(@source)
  end

  def test_non_superuser_still_counts_sessions_with_hidden_backend_type
    role = "#{@app}_user"
    @admin.exec("CREATE ROLE #{@admin.quote_ident(role)} LOGIN CREATEDB")
    create(@source, token: "restricted")
    @admin.exec("ALTER DATABASE #{@admin.quote_ident(@source)} OWNER TO #{@admin.quote_ident(role)}")
    connection(@source) do |db|
      db.exec("GRANT ALL ON SCHEMA public TO #{@admin.quote_ident(role)}")
      db.exec("ALTER TABLE schema_migrations OWNER TO #{@admin.quote_ident(role)}")
      db.exec("ALTER TABLE ar_internal_metadata OWNER TO #{@admin.quote_ident(role)}")
      db.exec("ALTER TABLE resources OWNER TO #{@admin.quote_ident(role)}")
    end
    [ @main, @linked ].each do |path|
      yaml = File.join(path, "config/database.yml")
      File.write(yaml, File.read(yaml).sub("username: rw_test", "username: #{role}"))
    end

    PG.connect(host: @socket, hostaddr: "", user: "rw_test", port: 5432, dbname: @source, application_name: "") do
      PG.connect(host: @socket, hostaddr: "", user: role, port: 5432, dbname: "postgres") do |db|
        types = db.exec_params("SELECT backend_type FROM pg_catalog.pg_stat_activity WHERE datname = $1", [ @source ]).column_values(0)
        assert_equal [ nil ], types
      end
      assert_failure(/#{@source} is in use by unknown session/)
      refute_includes names, @target
      enable_cloning(on_busy: "dump")
      output = run_ok(@linked, "setup")
      assert_includes output, "active connections (unknown session)"
      assert_includes output, "pg_dump/pg_restore"
      assert_equal "restricted", token(@target)
    end

    connection(@target) do
      out, status = run_app(@linked, "archive")
      refute status.success?, out
      assert_includes out, "Active connections"
    end
    run_ok(@linked, "archive")
    refute_includes names, @target
  end

  def test_copy_preserves_non_utf8_encoding_on_idle_and_busy_sources
    enable_cloning(%w[primary queue], on_busy: "dump")
    queue = database("development_queue", nil)
    [ @source, queue ].each do |name|
      create(name, token: "original", options: "TEMPLATE template0 ENCODING 'LATIN1' LC_COLLATE 'C' LC_CTYPE 'C'")
    end
    connection(queue) { run_ok(@linked, "setup") }
    assert_equal locale(@source), locale(@target)
    assert_equal locale(queue), locale(database("development_queue"))
  end

  def test_only_unsupported_filesystem_clone_errors_fall_back
    create(@source, token: "main", options: "TEMPLATE template0 ENCODING 'LATIN1' LC_COLLATE 'C' LC_CTYPE 'C'")
    File.open(File.join(@linked, "config/application.rb"), "a") do |file|
      file.puts <<~'RUBY'
        require "active_record/connection_adapters/postgresql_adapter"
        module UnsupportedVolume
          def select_value(sql, ...)
            return 1 if sql.to_s.include?("name = 'file_copy_method'")
            super
          end

          def execute(sql, ...)
            return if sql.start_with?("SET file_copy_method")
            if sql.include?("STRATEGY = FILE_COPY")
              reason = ENV.fetch("CLONE_ERROR")
              sql = %Q{DO $$ BEGIN RAISE EXCEPTION 'could not clone file "from" to "to": #{reason}' USING ERRCODE = 'XX000'; END $$}
            end
            super(sql, ...)
          end
        end
        ActiveRecord::ConnectionAdapters::PostgreSQLAdapter.prepend(UnsupportedVolume)
      RUBY
    end

    assert_failure(/Input.*output error/, env: { "CLONE_ERROR" => "Input/output error" })
    refute_includes names, @target
    output = run_ok(@linked, "setup", env: { "CLONE_ERROR" => "Operation not supported" })
    assert_includes output, "ordinary template copy (filesystem cloning unsupported)"
    assert_equal "main", token(@target)
    assert_equal locale(@source), locale(@target)
  end

  def test_busy_source_preserves_icu_locale_and_rules
    skip "PostgreSQL build lacks ICU" if @admin.exec("SELECT 1 FROM pg_collation WHERE collprovider = 'i' LIMIT 1").ntuples.zero?
    enable_cloning(on_busy: "dump")
    options = "TEMPLATE template0 LOCALE_PROVIDER icu ICU_LOCALE 'de-DE'"
    options += " ICU_RULES '&a < g'" if @admin.server_version >= 160000
    create(@source, token: "main", options:)
    connection(@source) { run_ok(@linked, "setup") }
    assert_equal locale(@source), locale(@target)
  end

  def test_localized_diagnostics_are_switched_off_for_the_copy_when_permitted
    create(@source, token: "main")
    File.open(File.join(@linked, "config/application.rb"), "a") do |file|
      file.puts <<~'RUBY'
        require "active_record/connection_adapters/postgresql_adapter"
        module LocalizedPostgres
          def select_value(sql, ...)
            return 1 if sql.to_s.include?("name = 'file_copy_method'")
            return "de_DE.UTF-8" if sql == "SHOW lc_messages"
            super
          end

          def execute(sql, ...)
            if sql == "SET lc_messages = 'C'"
              File.open(ENV.fetch("EVENTS"), "a") { |io| io.puts "untranslated" }
              sql = "DO $$ BEGIN RAISE insufficient_privilege; END $$" if ENV["UNPRIVILEGED"]
            elsif ENV["UNPRIVILEGED"] && (sql.include?("STRATEGY = FILE_COPY") || sql == "SET file_copy_method = clone")
              raise "Unexpected clone attempt"
            elsif sql.start_with?("SET file_copy_method")
              return
            end
            super(sql, ...)
          end
        end
        ActiveRecord::ConnectionAdapters::PostgreSQLAdapter.prepend(LocalizedPostgres)
      RUBY
    end
    output = run_ok(@linked, "setup", env: { "UNPRIVILEGED" => "1" })
    assert_includes output, "ordinary template copy (localized diagnostics)"
    assert_equal "main", token(@target)

    @admin.exec("DROP DATABASE #{@target}")
    assert_match(/FILE_COPY \(clone\)|filesystem cloning unsupported/, run_ok(@linked, "setup"))
    assert_equal "untranslated\nsetup\nuntranslated\nsetup\n", File.read(@events)
    assert_equal "main", token(@target)
  end

  def test_non_superuser_needs_set_privilege_to_switch_localized_diagnostics
    role = "#{@app}_locale_user"
    @admin.exec("CREATE ROLE #{@admin.quote_ident(role)} LOGIN CREATEDB")
    create(@source, token: "main")
    @admin.exec("ALTER DATABASE #{@admin.quote_ident(@source)} OWNER TO #{@admin.quote_ident(role)}")
    connection(@source) do |db|
      db.exec("GRANT ALL ON SCHEMA public TO #{@admin.quote_ident(role)}")
      db.exec("ALTER TABLE schema_migrations OWNER TO #{@admin.quote_ident(role)}")
      db.exec("ALTER TABLE ar_internal_metadata OWNER TO #{@admin.quote_ident(role)}")
      db.exec("ALTER TABLE resources OWNER TO #{@admin.quote_ident(role)}")
    end
    [ @main, @linked ].each do |path|
      yaml = File.join(path, "config/database.yml")
      File.write(yaml, File.read(yaml).sub("username: rw_test", "username: #{role}"))
    end
    File.open(File.join(@linked, "config/application.rb"), "a") do |file|
      file.puts <<~'RUBY'
        require "active_record/connection_adapters/postgresql_adapter"
        module LocalizedRolePostgres
          def select_value(sql, ...)
            return 1 if sql.to_s.include?("name = 'file_copy_method'")
            return "de_DE.UTF-8" if sql == "SHOW lc_messages"
            super
          end

          def execute(sql, ...)
            return if sql.start_with?("SET file_copy_method")
            super
          end
        end
        ActiveRecord::ConnectionAdapters::PostgreSQLAdapter.prepend(LocalizedRolePostgres)
      RUBY
    end

    output = run_ok(@linked, "setup")
    assert_includes output, "ordinary template copy (localized diagnostics)"
    assert_equal "main", token(@target)

    @admin.exec("DROP DATABASE #{@admin.quote_ident(@target)}")
    @admin.exec("GRANT SET ON PARAMETER lc_messages TO #{@admin.quote_ident(role)}")
    output = run_ok(@linked, "setup")
    assert_match(/FILE_COPY \(clone\)|filesystem cloning unsupported/, output)
    assert_equal "main", token(@target)
  end

  def test_dump_tools_receive_resolved_ssl_options
    enable_cloning(on_busy: "dump")
    create(@source, token: "shared")
    yaml = File.join(@linked, "config/database.yml")
    File.write(yaml, File.read(yaml).sub("adapter: postgresql", <<~OPTIONS.strip.gsub("\n", "\n  ")))
      adapter: postgresql
      sslcert: /example/client.crt
      sslkey: /example/client.key
      sslrootcert: /example/root.crt
      connect_timeout: 12
    OPTIONS
    tools = File.join(@directory, "tools")
    Dir.mkdir(tools)
    %w[pg_dump pg_restore].each do |tool|
      executable = File.join(tools, tool)
      File.write(executable, <<~SH)
        #!/bin/sh
        test "$PGSSLCERT" = /example/client.crt && test "$PGSSLKEY" = /example/client.key &&
          test "$PGSSLROOTCERT" = /example/root.crt && test "$PGCONNECT_TIMEOUT" = 12 || exit 2
        PATH="$ORIGINAL_PATH" exec #{tool} "$@"
      SH
      File.chmod(0o755, executable)
    end
    env = { "PATH" => "#{tools}:#{ENV.fetch("PATH")}", "ORIGINAL_PATH" => ENV.fetch("PATH") }
    connection(@source) do
      assert_includes run_ok(@linked, "setup", env:), "pg_dump/pg_restore"
    end
    assert_equal "shared", token(@target)
  end

  def test_schema_dump_cannot_overwrite_a_copy_without_migration_history
    create(@source, token: "preserve me")
    connection(@source) { |db| db.exec("DROP TABLE schema_migrations") }
    File.write(File.join(@linked, "db/schema.rb"), <<~SCHEMA)
      ActiveRecord::Schema[8.0].define do
        create_table(:resources, force: :cascade) { |t| t.string :token }
      end
    SCHEMA
    assert_failure(/without a migration table/)
    refute_includes names, @target
    assert_empty names.grep(/\Arailtree_clone_/)
    refute File.exist?(@events)
    assert_equal "preserve me", token(@source)
  end

  def test_missing_source_and_preexisting_target_use_normal_preparation
    output = run_ok(@linked, "setup")
    assert_includes output, "#{@source} is missing"
    assert_includes names, @target
    create(@source, token: "new")
    assert_includes run_ok(@linked, "setup"), "Keeping existing #{@target}"
    refute table?(@target, "resources")
  end

  def test_reset_rebuilds_using_the_selected_strategy_in_single_boot_setup
    File.unlink(File.join(@linked, "bin/setup"))
    File.write(File.join(@linked, "db/schema.rb"), "ActiveRecord::Schema[8.0].define { create_table :widgets }")
    File.write(File.join(@linked, "db/seeds.rb"), "")
    create(@source, token: "main")
    create(@target, token: "old")
    run_ok(@linked, "reset")
    assert_equal "main", token(@target)
    assert_equal "main", token(@source)
  end

  def test_reset_validates_secondary_sources_and_handles_absent_or_unselected_primary
    enable_cloning(%w[queue primary])
    queue_source = database("development_queue", nil)
    queue = database("development_queue")
    create(queue_source, "production", token: "jobs")
    create(@target, token: "edited")
    output, status = run_app(@linked, "reset")
    refute status.success?, output
    assert_includes output, "environment metadata"
    assert_equal "edited", token(@target)

    connection(queue_source) { |db| db.exec("UPDATE ar_internal_metadata SET value = 'development' WHERE key = 'environment'") }
    assert_includes run_ok(@linked, "reset"), "#{@source} is missing"
    refute table?(@target, "resources")
    assert_equal "jobs", token(queue)

    enable_cloning(%w[queue])
    create(@source, token: "main")
    connection(queue_source) { |db| db.exec("UPDATE resources SET token = 'updated'") }
    run_ok(@linked, "reset")
    refute table?(@target, "resources")
    assert_equal "updated", token(queue)
  end

  def test_agent_hooks_serialize_without_pruning
    enable_cloning(prune: false)
    create(@source, token: "main")
    results = Array.new(2) { Thread.new { run_app(@linked, "hook") } }.map(&:value)
    results.each { |out, status| assert status.success?, out }
    assert_equal 1, results.count { |out, _| out.include?("Copied #{@source}") }
    assert_equal "setup\n", File.read(@events)
    assert_equal "main", token(@target)
  end

  def test_preparation_detaches_only_the_new_primary_and_cleanup_can_retry
    enable_cloning(%w[primary queue])
    create(@source, token: "main")
    create(database("development_queue", nil), token: "jobs")
    env = { "PREPARE_CLONE" => "yes", "CALLBACK" => "yes" }
    run_ok(@linked, "setup", env:)
    assert_equal "detached", token(@target)
    assert_equal "jobs", token(database("development_queue"))
    connection(@target) { |db| db.exec("UPDATE resources SET token = 'local'") }
    run_ok(@linked, "setup", env:)
    assert_equal "local", token(@target)
    remove_linked
    before = names.sort
    output, status = run_app(@main, "prune", env: env.merge("CALLBACK" => "fail"))
    refute status.success?, output
    assert_includes output, "callback failed"
    assert_equal before, names.sort
    run_ok(@main, "prune", env:)
    assert_equal %w[setup setup local local], File.readlines(@events, chomp: true)
    refute_includes names, @target
    assert_equal "main", token(@source)
  end

  def test_failed_preparation_discards_the_temporary_copy
    create(@source, token: "main")
    before = names.sort
    assert_failure(/preparation failed/, env: { "PREPARE_CLONE" => "fail" })
    assert_failure(/prepare_primary_clone failed/, env: { "PREPARE_CLONE" => "reject" })
    assert_equal before, names.sort
    assert_equal "main", token(@source)
  end

  def test_cleanup_requires_preparation_for_the_same_schema_path
    create(@source, token: "main")
    connection(@source) { |db| db.exec("CREATE SCHEMA alternate") }
    env = { "PREPARE_CLONE" => "yes", "CALLBACK" => "yes" }
    run_ok(@linked, "setup", env:)
    yaml = File.join(@linked, "config/database.yml")
    File.write(yaml, File.read(yaml).sub("primary:", "primary:\n    schema_search_path: alternate,public"))
    output, status = run_app(@linked, "archive", env:)
    refute status.success?, output
    assert_includes output, "Cannot run before_database_drop"
    assert_equal "detached", token(@target)
    assert_equal "setup\n", File.read(@events)
  end

  def test_adding_preparation_later_does_not_authorize_an_unprepared_copy
    create(@source, token: "main")
    run_ok(@linked, "setup")
    env = { "PREPARE_CLONE" => "yes", "CALLBACK" => "yes" }
    output, status = run_app(@linked, "archive", env:)
    refute status.success?, output
    assert_includes output, "Cannot run before_database_drop"
    assert_equal "main", token(@target)
    assert_equal "setup\n", File.read(@events)
  end

  def test_callback_cannot_act_on_a_copy_even_from_a_different_checkout
    create(@source, token: "main")
    env = { "CALLBACK" => "yes" }
    assert_failure(/before_database_drop/, env:)
    refute_includes names, @target
    run_ok(@linked, "setup")
    state = JSON.parse(File.read(@store.checkout_state_path(@tree)))
    registration = JSON.parse(File.read(@store.registry_path)).dig("worktrees", @linked)
    assert_equal true, state.fetch("primary_clone")
    assert_equal true, registration.fetch("primary_clone")
    assert_equal state.fetch("instance"), registration.fetch("instance")
    remove_linked
    preview, status = run_app(@main, "prune", "--dry-run", env:)
    refute status.success?, preview
    assert_includes preview, "Cannot run before_database_drop"
    refute_includes preview, "Would drop"
    out, status = run_app(@main, "prune", env:)
    refute status.success?, out
    assert_includes out, "Cannot run before_database_drop"
    assert_equal "setup\n", File.read(@events)
    assert_equal "main", token(@target)
    run_ok(@main, "prune")
    refute_includes names, @target
    assert_equal "main", token(@source)
  end

  def test_metadata_blocks_a_callback_even_with_an_ordinary_registration
    register_linked
    create(@target, token: "shared")
    connection(@target) do |db|
      db.exec_params("INSERT INTO ar_internal_metadata (key, value) VALUES ('railtree_cloned_from', $1)", [ @source ])
    end
    output, status = run_app(@linked, "archive", env: { "CALLBACK" => "yes" })
    refute status.success?, output
    assert_includes output, "Cannot run before_database_drop"
    refute File.exist?(@events)
    assert_equal "shared", token(@target)
  end

  def test_registry_blocks_a_callback_when_the_cleanup_branch_sees_unmarked_metadata
    create(@source, token: "shared")
    connection(@source) do |db|
      db.exec(<<~SQL)
        CREATE SCHEMA alternate;
        CREATE TABLE alternate.ar_internal_metadata (LIKE public.ar_internal_metadata INCLUDING ALL);
        INSERT INTO alternate.ar_internal_metadata SELECT * FROM public.ar_internal_metadata;
      SQL
    end
    yaml = File.join(@linked, "config/database.yml")
    File.write(yaml, File.read(yaml).sub("primary:", "primary:\n    schema_search_path: alternate,public"))
    run_ok(@linked, "setup")
    connection(@target) do |db|
      assert_equal @source, db.exec("SELECT value FROM alternate.ar_internal_metadata WHERE key = 'railtree_cloned_from'").getvalue(0, 0)
      assert_empty db.exec("SELECT value FROM public.ar_internal_metadata WHERE key = 'railtree_cloned_from'").values
    end
    remove_linked
    output, status = run_app(@main, "prune", env: { "CALLBACK" => "yes" })
    refute status.success?, output
    assert_includes output, "Cannot run before_database_drop"
    assert_equal "setup\n", File.read(@events)
    assert_equal "shared", token(@target)
    assert_equal [ @linked ], @registry.candidates("prune")
    run_ok(@main, "prune")
    refute_includes names, @target
    assert_equal "shared", token(@source)
  end

  def test_failed_dump_missing_tools_and_interrupted_copy_do_not_publish_partial_databases
    enable_cloning(on_busy: "dump")
    create(@source, token: "main")
    connection(@source) do
      tools = File.join(@directory, "tools")
      Dir.mkdir(tools)
      git_bin = ENV.fetch("PATH").split(File::PATH_SEPARATOR).map { |dir| File.join(dir, "git") }.find { |path| File.executable?(path) }
      File.symlink(git_bin, File.join(tools, "git"))
      assert_failure(/Install PostgreSQL client tools/, env: { "PATH" => tools })
      dump = File.join(tools, "pg_dump")
      env = { "PATH" => "#{tools}:#{ENV.fetch("PATH")}" }
      File.write(dump, "#!/bin/sh\nexit 1\n")
      File.chmod(0o755, dump)
      assert_failure(/pg_dump or pg_restore failed/, env:)
      File.write(dump, "#!/bin/sh\nkill -INT $PPID\n")
      assert_failure(/Interrupt|aborted|pre_setup failed|prepare failed/, env:)
      refute_includes names, @target
      assert_empty names.grep(/\Arailtree_clone_/)
      refute File.exist?(@store.setup_marker_path)
    end
    run_ok(@linked, "hook")
    assert_equal "main", token(@target)
  end

  def test_source_must_be_development_and_owned_by_the_current_user
    create(@source, "production")
    assert_failure(/environment metadata/)
    @admin.exec("ALTER DATABASE #{@source} OWNER TO pg_database_owner")
    assert_failure(/Another user owns/)
    refute_includes names, @target
  end

  def test_refuses_unknown_roles_replicas_unconventional_names_and_unsafe_connections
    enable_cloning([ "unknown" ], prune: false)
    assert_failure(/managed PostgreSQL/)
    enable_cloning(prune: false)
    yaml = File.join(@linked, "config/database.yml")
    original = File.read(yaml)
    {
      original.sub("primary:", "primary:\n    replica: true") => /managed PostgreSQL/,
      original.sub('<%= Railtree.database("development") %>', "custom") => /conventional source #{@source}/,
      original.sub('<%= Railtree.database("development") %>', @app) => /conventional source #{@source}/,
      original.sub("#{@app}_production", @source) => /outside development/,
      original.sub(@socket, "remote.invalid") => /remote or ambiguous/
    }.each do |settings, pattern|
      File.write(yaml, settings)
      assert_failure(pattern)
    end
    refute_includes names, @target
  end

  private
    def assert_failure(pattern, env: {})
      out, status = run_app(@linked, "setup", env:)
      refute status.success?, out
      assert_match pattern, out
    end

    def enable_cloning(roles = [ "primary" ], prune: true, on_busy: nil)
      clone = { "roles" => Array(roles) }
      clone["on_busy"] = on_busy if on_busy
      write_config(@linked, "name" => @app, "database" => {
        "prune" => prune,
        "strategy" => "clone",
        "clone" => clone
      })
    end

    def locale(name)
      @admin.exec_params(<<~SQL, [ name ]).first
        SELECT encoding, datcollate, datctype, datlocprovider, to_jsonb(d)->>'datlocale' AS locale,
               to_jsonb(d)->>'daticulocale' AS icu_locale, to_jsonb(d)->>'daticurules' AS rules
        FROM pg_database d WHERE datname = $1
      SQL
    end

    def token(name)
      connection(name) { |db| db.exec("SELECT token FROM resources").getvalue(0, 0) }
    end

    def table?(name, table)
      connection(name) { |db| db.exec_params("SELECT to_regclass($1)", [ table ]).getvalue(0, 0) }
    end

    def start_autovacuum(name)
      connection(name) do |db|
        db.exec(<<~SQL) unless table?(name, "autovacuum_target")
          CREATE TABLE autovacuum_target (id serial PRIMARY KEY, payload text)
            WITH (autovacuum_vacuum_threshold = 0, autovacuum_vacuum_scale_factor = 0,
                  autovacuum_vacuum_cost_delay = 100, autovacuum_vacuum_cost_limit = 1);
        SQL
        db.exec(<<~SQL)
          INSERT INTO autovacuum_target (payload) SELECT md5(i::text) FROM generate_series(1, 10000) i;
          DELETE FROM autovacuum_target;
        SQL
      end
      Timeout.timeout(15) { sleep 0.05 until autovacuum_active?(name) }
      backends = @admin.exec_params(
        "SELECT pg_stat_get_db_numbackends(oid) FROM pg_catalog.pg_database WHERE datname = $1",
        [ name ]
      ).getvalue(0, 0).to_i
      assert_operator backends, :>=, 1
    end

    def autovacuum_active?(name)
      @admin.exec_params(
        "SELECT 1 FROM pg_catalog.pg_stat_activity WHERE datname = $1 AND backend_type = 'autovacuum worker'",
        [ name ]
      ).ntuples.positive?
    end
end
