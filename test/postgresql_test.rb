require "test_helper"
require "railtree/registry"
require_relative "support/postgresql"

class PostgreSQLTest < Minitest::Test
  include RepositoryFixture
  include PostgreSQL

  def test_provision_retries_before_completion_and_cleanup_uses_the_orphan_scope
    write_config(@linked, "name" => @app, "setup" => { "provision" => true }, "database" => { "prune" => true })
    assert_failure(/after_setup failed/, @linked, "hook", env: { "PROVISION" => "fail" })
    refute File.exist?(@store.setup_marker_path)
    run_ok(@linked, "hook", env: { "PROVISION" => "yes" })
    assert File.exist?(@store.setup_marker_path)
    run_ok(@linked, "hook", env: { "PROVISION" => "fail" })
    remove_linked
    run_ok(@main, "prune", env: { "CALLBACK" => "target" })
    scope = database("development")
    assert_equal ["setup", "provision #{scope}", "setup", "provision #{scope}", "#{scope} #{scope}"], File.readlines(@events, chomp: true)
  end

  def test_custom_setup_with_pruning_requires_registration_from_this_run
    marker = @store.setup_marker_path
    untracked = { "name" => @app, "setup" => { "command" => [ "bin/rails", "db:create", "db:migrate" ] }, "database" => { "prune" => true } }
    write_config(@linked, untracked)
    assert_failure(/did not register.*db:prepare/, @linked, "setup")
    refute File.exist?(marker)

    write_config(@linked, "name" => @app, "setup" => { "command" => [ "bin/rails", "db:prepare" ] }, "database" => { "prune" => true })
    run_ok(@linked, "hook")
    assert File.exist?(marker)
    assert_includes names, database("development")

    write_config(@linked, untracked)
    assert_failure(/did not register.*db:prepare/, @linked, "setup")
    refute File.exist?(marker)
  end

  def test_callbacks_load_each_targets_column_types_and_restore_the_callers
    second = "#{@linked}-uuid"
    register_linked
    git(@main, "worktree", "add", "--detach", second)
    other = Railtree::GitWorktree.new(second)
    register_linked(other)
    create(database("development", nil), token: "main")
    create(database("development"), token: "integer")
    uuid = SecureRandom.uuid
    name = database("development", other)
    create(name)
    connection(name) do |db|
      db.exec("CREATE TABLE resources (id uuid PRIMARY KEY)")
      db.exec_params("INSERT INTO resources VALUES ($1)", [ uuid ])
    end
    remove_linked
    git(@main, "worktree", "remove", second)
    script = <<~'APP'
      require "railtree/postgresql/workflow"
      ids = [Resource.first.id]
      Rails.application.config.railtree.before_database_drop = ->(_connection, _target) { ids << Resource.first.id }
      Railtree::PostgreSQL::Workflow.run_cleanup("prune")
      puts JSON.generate(ids << Resource.first.id)
    APP
    output = run_ok(@main, "runner", script, script: "bin/rails")
    assert_equal [ 1, 1, uuid, 1 ], JSON.parse(output.lines.last)
  end

  def test_before_database_drop_receives_the_target_connection
    register_linked
    primary = database("development")
    create(primary, token: "with-conn")
    remove_linked
    run_ok(@main, "prune", env: { "CALLBACK" => "conn" })
    assert_equal "with-conn\n", File.read(@events)
    refute_includes names, primary
  end

  def test_prune_dry_run_previews_verified_orphans_without_dropping_or_invoking_callbacks
    register_linked
    primary = database("development")
    queue = database("development_queue")
    create(primary, token: "keep-dry")
    create(queue)
    remove_linked

    output = run_ok(@main, "prune", "--dry-run", env: { "CALLBACK" => "yes" })
    assert_includes output, "Would drop #{primary}"
    assert_includes output, "Would drop #{queue}"
    refute File.exist?(@events)
    assert_includes names, primary
    assert_includes names, queue
    assert_equal [ @linked ], @registry.candidates("prune")

    run_ok(@main, "prune", env: { "CALLBACK" => "yes" })
    assert_equal "keep-dry\n", File.read(@events)
    refute_includes names, primary
    refute_includes names, queue
  end

  def test_setup_and_cleanup_refuse_a_different_cluster_even_with_matching_databases
    run_ok(@linked, "setup")
    second = PostgreSQL.start_cluster
    refute_nil second
    primary = database("development")
    [ @main, @linked ].each do |path|
      yaml = File.join(path, "config/database.yml")
      File.write(yaml, File.read(yaml).sub(@socket, second))
    end
    assert_failure(/PostgreSQL server changed/, @linked, "setup")
    remove_linked
    assert_failure(/PostgreSQL server changed/, @main, "prune")
    assert_equal [ @linked ], @registry.candidates("prune")
    PG.connect(host: second, user: "rw_test", port: 5432, dbname: "postgres") do |admin|
      assert_equal File.realpath(File.join(second, "data")), File.realpath(admin.exec("SHOW data_directory").getvalue(0, 0))
      admin.exec("CREATE DATABASE #{primary}")
      PG.connect(host: second, user: "rw_test", port: 5432, dbname: primary) do |db|
        db.exec("CREATE TABLE ar_internal_metadata (key text PRIMARY KEY, value text)")
        db.exec("INSERT INTO ar_internal_metadata VALUES ('environment', 'development')")
      end
      assert_failure(/PostgreSQL server changed/, @main, "prune")
      assert_includes admin.exec("SELECT datname FROM pg_database").column_values(0), primary
    end
    assert_includes names, primary
    assert_equal [ @linked ], @registry.candidates("prune")
    write_app(@main)
    run_ok(@main, "prune")
    refute_includes names, primary
  end

  def test_auto_discovered_roles_survive_repeated_setup_and_cleanup_ignores_unrecorded_roles
    run_ok(@linked, "setup")
    cable = database("development_cable")
    assert_includes names, cable
    # Remove cable from linked database.yml and re-run setup; registry still remembers cable.
    yaml = File.join(@linked, "config/database.yml")
    File.write(yaml, File.read(yaml).sub(/  cable:\n(?:    .*\n)+/, ""))
    run_ok(@linked, "setup")
    remove_linked
    # Add an unrelated role in main's database.yml; cleanup only drops what linked recorded.
    main_yaml = File.join(@main, "config/database.yml")
    File.write(main_yaml, File.read(main_yaml).sub("\ntest:\n", <<~'OTHER'.gsub(/^/, "  ").prepend("\n") + "test:\n"))
      other:
        <<: *default
        database: <%= Railtree.database("development", "other") %>
    OTHER
    unrelated = database("development_other")
    create(unrelated)
    run_ok(@main, "prune")
    refute_includes names, cable
    assert_includes names, unrelated
    assert_empty @registry.candidates("prune")
  end

  def test_empty_setup_initializes_only_new_databases_and_can_be_archived
    FileUtils.rm(Dir[File.join(@linked, "db/*_schema.rb")])
    run_ok(@linked, "setup")
    %w[development development_queue development_cable test].each do |suffix|
      env = suffix == "test" ? "test" : "development"
      connection(database(suffix)) do |db|
        assert_equal env, db.exec("SELECT value FROM ar_internal_metadata WHERE key='environment'").getvalue(0, 0)
      end
    end
    run_ok(@linked, "archive")
    assert_empty names & %w[development development_queue development_cable test].map { |suffix| database(suffix) }

    create(database("development"), nil)
    run_ok(@linked, "setup")
    assert_failure(/metadata/, @linked, "archive")
    assert_includes names, database("development")
  end

  def test_test_reset_does_not_claim_untouched_empty_development_databases
    register_linked
    create(database("development"), nil)
    create(database("test"), "test")
    File.write(File.join(@linked, "db/schema.rb"), "")
    env = { "RAILS_ENV" => "test", "RAILTREE_SETUP" => @tree.identity }
    run_ok(@linked, "db:reset", script: "bin/rails", env:)
    connection(database("development")) do |db|
      assert_nil db.exec("SELECT to_regclass('ar_internal_metadata')").getvalue(0, 0)
    end
    connection(database("test")) do |db|
      assert_equal "test", db.exec("SELECT value FROM ar_internal_metadata WHERE key='environment'").getvalue(0, 0)
    end
    assert_failure(/metadata/, @linked, "archive")
  end

  def test_archive_releases_idle_boot_connections_but_refuses_external_clients
    register_linked
    primary = database("development")
    create(primary)
    FileUtils.mkdir_p(File.join(@linked, "config/initializers"))
    File.write(File.join(@linked, "config/initializers/query.rb"), <<~RUBY)
      Rails.application.config.after_initialize do
        ActiveRecord::Base.connection_pool.with_connection { |db| db.select_value("SELECT 1") }
      end
    RUBY
    connection(primary) do |db|
      assert_failure(/Active connections/, @linked, "archive")
      assert_equal "1", db.exec("SELECT 1").getvalue(0, 0)
    end
    run_ok(@linked, "archive")
    refute_includes names, primary
  end

  def test_external_roles_do_not_prevent_cleanup
    [ @main, @linked ].each do |path|
      write_config(path, "name" => @app, "database" => { "prune" => true, "external" => %w[cache catalog] })
      yaml = File.join(path, "config/database.yml")
      File.write(yaml, File.read(yaml).sub("\ntest:\n", <<~'ROLES'.gsub(/^/, "  ").prepend("\n") + "test:\n"))
        cache:
          <<: *default
          database: <%= Railtree.database("development") %>
          database_tasks: false
        catalog:
          adapter: postgresql
          host: catalog.invalid
          database: catalog
          database_tasks: false
      ROLES
    end
    run_ok(@linked, "setup")
    assert_includes names, database("development")
    run_ok(@linked, "archive")
    assert_empty names.grep(/\A#{database("")}/)

    run_ok(@linked, "setup")
    remove_linked
    run_ok(@main, "prune")
    assert_empty names.grep(/\A#{database("")}/)
  end

  def test_cleanup_guards_replicas_active_sessions_and_reset_with_external_roles
    [ @main, @linked ].each do |path|
      write_config(path, "name" => @app, "database" => {
        "prune" => true, "strategy" => "clone", "external" => %w[cache catalog]
      })
      yaml = File.join(path, "config/database.yml")
      File.write(yaml, <<~YAML)
        default: &default
          adapter: postgresql
          host: #{@socket}
          port: 5432
          username: rw_test
        development:
          primary:
            <<: *default
            database: <%= Railtree.database("development") %>
          queue:
            <<: *default
            database: <%= Railtree.database("development", "queue") %>
            migrations_paths: db/queue_migrate
          cable:
            <<: *default
            database: <%= Railtree.database("development", "cable") %>
            migrations_paths: db/cable_migrate
          cache:
            <<: *default
            database: <%= Railtree.database("development") %>
            database_tasks: false
          catalog:
            adapter: postgresql
            host: catalog.invalid
            database: catalog
            database_tasks: false
        test:
          primary:
            <<: *default
            database: <%= Railtree.database("test") %>
          catalog:
            adapter: postgresql
            host: catalog.invalid
            database: catalog
            database_tasks: false
        production:
          <<: *default
          database: #{@app}_production
      YAML
    end
    create(database("development", nil), token: "main")
    run_ok(@linked, "setup")
    assert_includes names, database("development")

    connection(database("development")) do
      assert_failure(/Active connections/, @linked, "archive")
    end
    assert_includes names, database("development")

    run_ok(@linked, "reset")
    assert_includes names, database("development")

    # A replica still fails cleanup even if listed in database.external.
    database_yml = File.join(@linked, "config/database.yml")
    original_database = File.read(database_yml)
    write_config(@linked, "name" => @app, "database" => {
      "prune" => true, "strategy" => "clone", "external" => %w[cache catalog reader]
    })
    File.write(database_yml, original_database.sub("\ntest:\n", <<~'REPLICA'.gsub(/^/, "  ").prepend("\n") + "test:\n"))
      reader:
        <<: *default
        database: <%= Railtree.database("development") %>
        replica: true
    REPLICA
    assert_failure(/Unexpected development database for reader/, @linked, "archive")

    # An external role with database_tasks enabled is not skipped by cleanup.
    write_config(@linked, "name" => @app, "database" => {
      "prune" => true, "strategy" => "clone", "external" => %w[cache catalog]
    })
    File.write(database_yml, original_database.sub("database: <%= Railtree.database(\"development\") %>\n    database_tasks: false",
      "database: <%= Railtree.database(\"development\") %>\n    database_tasks: true"))
    assert_failure(/Unexpected development database for cache/, @linked, "archive")

    File.write(database_yml, original_database)
    run_ok(@linked, "archive")
    assert_empty names.grep(/\A#{database("")}/)
  end

  def test_discovered_checkout_requires_setup_before_cleanup
    @registry.candidates("prune")
    assert_failure(/No recorded PostgreSQL server/, @linked, "archive")
    create(database("development"))
    assert_failure(/No recorded PostgreSQL server/, @linked, "archive")
    assert_includes names, database("development")
    run_ok(@linked, "setup")
    run_ok(@linked, "archive")
    refute_includes names, database("development")
  end

  def test_manual_archive_then_orca_archive_verifies_the_same_cluster_without_repeating_the_callback
    register_linked
    primary = database("development")
    create(primary, token: "released once")
    env = { "CALLBACK" => "yes" }

    run_ok(@linked, "archive", env:)
    refute_includes names, primary
    output = run_ok(@linked, "archive", env:)
    assert_includes output, "already absent"
    refute_includes output, "Dropped"
    assert_equal "released once\n", File.read(@events)

    yaml = File.join(@linked, "config/database.yml")
    File.write(yaml, File.read(yaml).sub(@socket, "remote.invalid"))
    assert_failure(/remote or ambiguous/, @linked, "archive", env:)
    remove_linked
    assert_equal [ @linked ], @registry.candidates("prune")
    run_ok(@main, "prune", env:)
    assert_empty @registry.candidates("prune")
    assert_equal "released once\n", File.read(@events)
  end

  def test_archived_checkout_can_be_prepared_again_or_replaced_at_the_same_path
    run_ok(@linked, "setup")
    marker = @store.setup_marker_path(@tree)
    state_path = @store.checkout_state_path(@tree)
    original = JSON.parse(File.read(state_path)).fetch("instance")
    run_ok(@linked, "archive")
    refute File.exist?(marker)
    run_ok(@linked, "hook")
    assert File.exist?(marker)
    assert_equal original, JSON.parse(File.read(state_path)).fetch("instance")
    assert_includes names, database("development")

    run_ok(@linked, "archive")
    remove_linked
    git(@main, "worktree", "add", "--quiet", "--detach", @linked)
    write_app(@linked)
    run_ok(@linked, "setup")
    new_tree = Railtree::GitWorktree.new(@linked)
    new_store = Railtree::StateStore.new(new_tree, config)
    refute_equal original, JSON.parse(File.read(new_store.checkout_state_path)).fetch("instance")
    assert_includes names, database("development")
  end

  def test_prunes_only_the_registered_set_and_runs_the_callback_on_its_primary
    register_linked
    selected = %w[development development_queue development_cable test test_0 test_15].map do |suffix|
      name = database(suffix)
      create(name, suffix.start_with?("test") ? "test" : "development", token: "orphan")
      name
    end
    keep = [ database("development", nil), database("test", nil), database("production", nil),
      database("production"), database("test_backup"), database("test_0_copy"), database("development_other"),
      "other_#{database("development")}" ]
    keep.each { |name| create(name, token: "keep") }
    remove_linked
    run_ok(@main, "prune", env: { "CALLBACK" => "yes" })
    assert_equal "orphan\n", File.read(@events)
    assert_empty names & selected
    assert_empty keep - names
    assert_empty @registry.candidates("prune")
  end

  def test_rejected_custom_reset_preserves_the_previous_checkouts_databases
    register_linked
    targets = %w[development development_queue development_cable test].map do |suffix|
      name = database(suffix)
      create(name, suffix == "test" ? "test" : "development", token: "original")
      name
    end
    remove_linked
    git(@main, "worktree", "add", "--quiet", "--detach", @linked)
    write_app(@linked)
    write_config(@linked, "name" => @app, "database" => { "prune" => true },
      "setup" => { "command" => [ "bin/rails", "db:prepare" ] })

    assert_failure(/Configure reset in your custom setup.command/, @linked, "reset", env: { "CALLBACK" => "yes" })
    refute File.exist?(@events)
    assert_empty targets - names
    targets.each do |name|
      connection(name) { |db| assert_equal "original", db.exec("SELECT token FROM resources").getvalue(0, 0) }
    end
  end

  def test_reused_path_blocks_direct_migrations_and_prepares_uuid_schema
    migration("20240101000001", "bigint")
    run_ok(@linked, "setup")
    primary = database("development")
    assert_equal "bigint", key_type(primary)
    remove_linked
    git(@main, "worktree", "add", "--quiet", "--detach", @linked)
    write_app(@linked)
    migration("20250101000001", "uuid")

    output, status = run_app(@linked, "db:prepare", script: "bin/rails")
    refute status.success?
    assert_includes output, "Previous checkout"
    assert_equal "bigint", key_type(primary)

    run_ok(@linked, "setup")
    assert_equal "uuid", key_type(primary)
    connection(primary) { |db| db.exec("INSERT INTO widgets DEFAULT VALUES") }
    git(@linked, "switch", "--quiet", "-c", "another-branch")
    run_ok(@linked, "setup")
    connection(primary) { |db| assert_equal "1", db.exec("SELECT count(*) FROM widgets").getvalue(0, 0) }
  end

  def test_archive_checks_the_entire_set_before_running_a_callback_or_dropping_anything
    primary = database("development")
    worker = database("test_15")
    create(primary, token: "archive")
    create(worker, nil)
    register_linked
    env = { "CALLBACK" => "yes" }
    connection(worker) do
      assert_failure(/Active connections/, @linked, "archive", env:)
    end
    assert_failure(/metadata/, @linked, "archive", env:)
    connection(worker) do |db|
      db.exec("CREATE TABLE ar_internal_metadata (key text PRIMARY KEY, value text)")
      db.exec("INSERT INTO ar_internal_metadata VALUES ('environment', 'production')")
    end
    assert_failure(/metadata/, @linked, "archive", env:)
    connection(worker) { |db| db.exec("UPDATE ar_internal_metadata SET value='test'") }
    @admin.exec("CREATE ROLE #{@app}")
    @admin.exec("ALTER DATABASE #{worker} OWNER TO #{@app}")
    assert_failure(/Another user owns/, @linked, "archive", env:)
    refute File.exist?(@events)
    assert_includes names, primary
    assert_includes names, worker

    @admin.exec("ALTER DATABASE #{worker} OWNER TO rw_test")
    @store.touch(@store.setup_marker_path(@tree))
    run_ok(@linked, "archive", env:)
    assert_equal "archive\n", File.read(@events)
    assert_empty names & [ primary, worker ]
    refute File.exist?(@store.setup_marker_path(@tree))
    remove_linked
    run_ok(@main, "prune")
    assert_empty @registry.candidates("prune")
  end

  def test_callback_failure_preserves_the_registration_and_blocks_replacement_before_setup
    primary = database("development")
    create(primary, token: "original")
    create(database("test"), "test")
    register_linked
    remove_linked
    git(@main, "worktree", "add", "--detach", @linked)
    write_app(@linked)
    assert_failure(/callback failed/, @linked, "setup", env: { "CALLBACK" => "fail" })
    assert_equal "original\n", File.read(@events)
    assert_includes names, primary
    assert_includes names, database("test")
    run_ok(@linked, "setup", env: { "CALLBACK" => "yes" })
    assert_equal "original\noriginal\nsetup\n", File.read(@events)
  end

  def test_unrelated_failure_warns_and_setup_continues_then_prune_retries
    other = "#{@linked}-other"
    git(@main, "worktree", "add", "--detach", other)
    primary = database("development", Railtree::GitWorktree.new(other))
    create(primary, token: "other")
    register_linked(Railtree::GitWorktree.new(other))
    git(@main, "worktree", "remove", other)
    output = run_ok(@linked, "setup", env: { "CALLBACK" => "fail" })
    assert_includes output, "callback failed"
    assert_equal "other\nsetup\n", File.read(@events)
    assert_equal [ other ], @registry.candidates("prune")
    run_ok(@linked, "prune", env: { "CALLBACK" => "yes" })
    refute_includes names, primary
    assert_includes names, database("development")
  end

  def test_interrupted_cleanup_recovers_without_primary_and_without_another_callback
    register_linked
    create(database("development_queue"))
    create(database("test_0"), "test")
    remove_linked
    output = run_ok(@main, "prune", env: { "CALLBACK" => "yes" })
    assert_includes output, "already absent"
    refute File.exist?(@events)
    assert_empty names & [ database("development_queue"), database("test_0") ]
    assert_empty @registry.candidates("prune")
  end

  def test_no_database_is_different_from_an_unavailable_server_or_an_unsafe_endpoint
    register_linked
    remove_linked
    yaml = File.join(@main, "config/database.yml")
    original = File.read(yaml)
    File.write(yaml, original.sub(@socket, "#{@socket}/absent"))
    assert_failure(/failed/, @main, "prune")
    assert_equal [ @linked ], @registry.candidates("prune")
    File.write(yaml, original.sub(@socket, "remote.invalid"))
    assert_failure(/remote or ambiguous/, @main, "prune")
    assert_equal [ @linked ], @registry.candidates("prune")
    File.write(yaml, original)
    run_ok(@main, "prune")
    assert_empty @registry.candidates("prune")
  end

  def test_an_independent_clone_sharing_the_server_keeps_its_live_databases
    clone = File.join(@directory, "clone")
    linked = File.join(@directory, "clone-worktree")
    git(@main, "clone", "--quiet", @main, clone)
    git(clone, "worktree", "add", "--detach", linked)
    other = Railtree::GitWorktree.new(linked)
    Railtree::Registry.new(other, config).candidates("prepare")
    foreign = database("development", other)
    create(foreign)
    create(database("development"))
    register_linked
    remove_linked
    run_ok(@main, "prune")
    assert_includes names, foreign
    refute_includes names, database("development")
  end

  def test_refuses_a_production_alias_even_when_rails_metadata_says_development
    primary = database("development")
    create(primary)
    register_linked
    remove_linked
    yaml = File.join(@main, "config/database.yml")
    File.write(yaml, File.read(yaml).sub("#{@app}_production", primary))
    assert_failure(/outside development and test/, @main, "prune")
    assert_includes names, primary
    assert_equal [ @linked ], @registry.candidates("prune")
  end

  def test_callback_restores_original_connection_and_changed_inventory_prevents_drops
    primary = database("development")
    create(primary, token: "orphan")
    create(database("development", nil), token: "main")
    register_linked
    remove_linked
    script = <<~'APP'
      require "railtree/postgresql/workflow"
      initial = ActiveRecord::Base.connection_db_config
      Rails.application.config.railtree.before_database_drop = ->(connection, _target) {
        raise "wrong target" unless Resource.pluck(:token) == ["orphan"]
        connection.execute("CREATE DATABASE #{connection.current_database.sub(/_development$/, '_test')}")
      }
      begin
        Railtree::PostgreSQL::Workflow.run_cleanup("prune")
      rescue Railtree::Error => error
        puts error.message
      end
      raise "not restored" unless initial == ActiveRecord::Base.connection_db_config && Resource.pluck(:token) == ["main"]
    APP
    output = run_ok(@main, "runner", script, script: "bin/rails")
    assert_includes output, "inventory changed"
    assert_includes names, primary
    assert_equal [ @linked ], @registry.candidates("prune")
  end

  def test_isolated_admin_connections_do_not_clobber_active_record_base
    create(database("development", nil), token: "main")
    script = <<~'APP'
      require "railtree/postgresql/client"
      initial = ActiveRecord::Base.connection_db_config
      client = Railtree::PostgreSQL::Client.new(initial.configuration_hash)
      client.connect("postgres") do |conn|
        raise "expected postgres" unless conn.current_database == "postgres"
        raise "ActiveRecord::Base clobbered" unless ActiveRecord::Base.connection_db_config == initial
      end
      raise "ActiveRecord::Base changed" unless ActiveRecord::Base.connection_db_config == initial
      puts Resource.pluck(:token).first
    APP
    output = run_ok(@main, "runner", script, script: "bin/rails")
    assert_equal "main", output.lines.last.strip
  end

  private
    def assert_failure(pattern, ...)
      output, status = run_app(...)
      refute status.success?, output
      assert_match pattern, output
    end

    def migration(version, type)
      File.write(File.join(@linked, "db/migrate/#{version}_create_widgets.rb"), <<~RUBY)
        class CreateWidgets < ActiveRecord::Migration[8.0]
          def change
            create_table :widgets, id: :#{type}
          end
        end
      RUBY
    end

    def key_type(name)
      connection(name) do |db|
        db.exec("SELECT data_type FROM information_schema.columns WHERE table_name='widgets' AND column_name='id'").getvalue(0, 0)
      end
    end
end
