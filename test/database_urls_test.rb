require "test_helper"
require "railtree/setup"
require "railtree/registry"
require_relative "support/postgresql"

class DatabaseUrlsTest < Minitest::Test
  include RepositoryFixture
  include PostgreSQL

  COMMAND = "exec"
  CURRENT = "puts ActiveRecord::Base.connection.current_database"

  def setup
    super
    @scratch = "#{@app}_scratch"
    @url = "postgresql:///#{@scratch}"
    @env = { "DATABASE_URL" => @url }
    create(@scratch, token: "keep")
  end

  def test_runner_uses_only_selected_roles_and_does_not_pass_urls_to_children
    create(database("development"))
    create(database("development_cable"))
    jobs = "#{@app}_jobs"
    create(jobs)
    env = { "PRIMARY_DATABASE_URL" => @url, "DATABASE_URL" => "postgresql:///ignored", "QUEUE_DATABASE_URL" => "postgres:///#{jobs}" }
    output = run_ok(@linked, COMMAND, "--roles=primary,queue", "runner", <<~'APP', "archive", env:)
      abort unless ARGV == ["archive"] && ENV.keys.grep(/DATABASE_URL\z/).empty?
      configs = ActiveRecord::Base.configurations
      abort unless configs.configs_for(env_name: "development").map(&:name) == ["cable"]
      abort unless configs.configs_for(env_name: "test").map(&:name) == ["primary"]
      puts ActiveRecord::Base.connection.current_database
      %w[queue cable].each do |name|
        ActiveRecord::Base.establish_connection(name.to_sym)
        puts ActiveRecord::Base.connection.current_database
      end
      system("bin/rails", "runner", "puts ActiveRecord::Base.connection.current_database", exception: true)
    APP
    assert_equal [ @scratch, jobs, database("development_cable"), database("development") ], output.lines.map(&:strip)
    refute File.exist?(@events)
    refute File.exist?(Railtree::Setup.marker_path(@tree, config))
  end

  def test_console_dbconsole_and_test_runner
    output = run_ok(@linked, COMMAND, "console", env: @env.merge("TERM" => "dumb"),
      stdin_data: "#{CURRENT}\nexit\n")
    assert_includes output, @scratch

    db_out = run_ok(@linked, COMMAND, "dbconsole", env: @env, stdin_data: "SELECT current_database();\n")
    assert_includes db_out, @scratch

    run_ok(@linked, COMMAND, "runner", "-e", "test", <<~'APP', env: @env)
      abort unless Rails.env.test?
      abort unless Resource.pluck(:token) == ["keep"]
      abort unless ActiveRecord::Base.configurations.configs_for(env_name: "test").empty?
      abort unless ActiveRecord::Base.configurations.configs_for(env_name: "development").size == 3
      require "active_record/test_databases"
      ActiveRecord::TestDatabases.create_and_load_schema(1, env_name: "test")
    APP
    refute_includes names, "#{@scratch}_1"
    refute_includes names, "#{@scratch}-1"
  end

  def test_named_override_preserves_the_writer_cookies_and_portless_url
    create(database("development"))
    write_config(@linked, "name" => @app, "server" => { "portless" => true }, "database" => { "prune" => true })
    path = File.join(@linked, "config/application.rb")
    File.write(path, File.read(path).sub("config.railtree.urls = false", 'config.session_store :cookie_store, key: "_shop"'))
    output = run_ok(@linked, COMMAND, "--roles=queue", "runner", <<~'APP', env: { "QUEUE_DATABASE_URL" => @url })
      puts ActiveRecord::Base.connection.current_database
      puts Rails.application.config.session_options.fetch(:key)
      puts Railtree.suffixed(:session_id)
      puts Rails.application.routes.default_url_options.fetch(:host)
      ActiveRecord::Base.establish_connection(:queue)
      puts ActiveRecord::Base.connection.current_database
    APP
    assert_equal [ database("development"), "_shop_#{@tree.identity}", "session_id_#{@tree.identity}",
      "test.localhost", @scratch ], output.lines.map(&:strip)
  end

  def test_selection_errors_never_echo_the_url
    reject(/Supply a database URL/, @linked, COMMAND, "console", env: {})
    reject(/No database configured/, @linked, COMMAND, "--roles=unknown", "console", env: { "UNKNOWN_DATABASE_URL" => @url })
    reject(/Worktree database/, @linked, COMMAND, "console", env: @env.merge("QUEUE_DATABASE_URL" => @url))
    reject(/Worktree database/, @linked, COMMAND, "console", env: { "DATABASE_URL" => "mysql2:///example?password=secret-marker" })
    reject(/Invalid database URL/, @linked, COMMAND, "console", env: { "DATABASE_URL" => "postgresql://user:secret-marker@bad host/db" })
    reject(/enables database tasks/, @linked, COMMAND, "console", env: { "DATABASE_URL" => "#{@url}?database_tasks=true" })
    reject(/during setup/, @linked, COMMAND, "console", env: @env.merge("RAILTREE_SETUP" => @tree.identity))
    reject(/linked development or test/, @main, COMMAND, "console")
    %w[production staging].each do |env|
      reject(/development or test/, @linked, COMMAND, "runner", "-e", env, CURRENT)
    end
    yaml = File.join(@linked, "config/database.yml")
    File.write(yaml, File.read(yaml).sub("primary:", "primary:\n    url: postgresql:///"))
    reject(/without url:/, @linked, COMMAND, "console")
  end

  def test_unsupported_commands_and_checkouts_never_run_setup
    %w[server test rake exec --roles= --roles=queue,].each do |argument|
      reject(/Usage:|invalid option/i, @linked, COMMAND, argument, "console")
    end
    reject(/Unexpected argument|Usage:/, @linked, "--reset", COMMAND, "console")
    write_config(@linked, "name" => "shop")
    File.write(File.join(@linked, "config/database.yml"), "development:\n  adapter: sqlite3\n  database: local.sqlite3\n")
    reject(/server adapter/, @linked, COMMAND, "console", env: { "DATABASE_URL" => "sqlite3:other.sqlite3" })
    write_config(@linked, "name" => "shop", "database" => false)
    reject(/require isolation/, @linked, COMMAND, "console")
    refute File.exist?(@events)
    refute File.exist?(File.join(@linked, "other.sqlite3"))
  end

  def test_normal_rails_commands_stay_strict
    create(database("development"))
    [ nil, "1", "true", "invalid" ].each do |flag|
      reject(/Worktree database/, @linked, "runner", CURRENT, script: "bin/rails",
        env: @env.merge("RAILTREE_ALLOW_DATABASE_URLS" => flag))
    end
    assert_equal @scratch, run_ok(@main, "runner", CURRENT, script: "bin/rails", env: @env).strip
    reject(/Invalid database URL/, @linked, "runner", CURRENT, script: "bin/rails",
      env: { "DATABASE_URL" => "postgresql://user:secret-marker@bad host/db" })
    assert_equal database("development"), run_ok(@linked, "runner", CURRENT, script: "bin/rails",
      env: { "DATABASE_URL" => "postgresql:///?username=rw_test&password=secret-marker&host=#{@socket}" }).strip
  end

  def test_postgresql_override_checks_the_decoded_name_before_connecting
    name = @app.ljust(63, "x")
    create(name, token: "original")
    command = [ @linked, COMMAND, "runner", CURRENT ]
    url = "postgresql:///#{name.chop}%78"
    assert_equal name, run_ok(*command, env: { "DATABASE_URL" => url }).strip
    reject(/exceeds 63 bytes/, *command, env: { "DATABASE_URL" => "postgresql:///#{name}x" })
    reject(/exceeds 63 bytes/, *command, env: { "DATABASE_URL" => "postgresql:///#{name.chop}%C3%A9" })
  end

  def test_ordinary_boot_ignores_unused_urls_and_respects_rails_precedence
    unused = { "UNUSED_DATABASE_URL" => "", "OTHER_DATABASE_URL" => "postgresql://bad host/db" }
    runner = [ "runner", "puts ActiveRecord::Base.connection_db_config.database" ]
    [ @main, @linked ].each do |root|
      run_ok(root, *runner, script: "bin/rails", env: unused)
    end
    run_ok(@linked, *runner, script: "bin/rails", env: { "RAILS_ENV" => "test", "QUEUE_DATABASE_URL" => "" })
    run_ok(@linked, *runner, script: "bin/rails", env: { "PRIMARY_DATABASE_URL" => "postgresql:///", "DATABASE_URL" => "" })
    yaml = File.join(@linked, "config/database.yml")
    File.write(yaml, File.read(yaml).sub("queue:", "queue:\n    url: postgresql:///"))
    run_ok(@linked, *runner, script: "bin/rails", env: { "QUEUE_DATABASE_URL" => "" })
    run_ok(@linked, "db:abort_if_pending_migrations", "--dry-run", script: "bin/rails", env: unused)
    write_config(@linked, "name" => "shop", "database" => false)
    run_ok(@linked, *runner, script: "bin/rails", env: unused)
  end

  def test_external_and_replica_connections_remain_hidden
    yaml = File.join(@linked, "config/database.yml")
    File.write(yaml, File.read(yaml).sub("queue:", "queue:\n    database_tasks: false").sub("cable:", "cable:\n    replica: true"))
    env = { "QUEUE_DATABASE_URL" => @url, "CABLE_DATABASE_URL" => @url }
    command = [ @linked, COMMAND, "--roles=queue,cable", "runner" ]
    reject(/Confirm unmanaged/, *command, CURRENT, env:)
    write_config(@linked, "name" => @app, "database" => { "prune" => true, "external" => [ "queue" ] })
    run_ok(*command, <<~'APP', env:)
      configs = ActiveRecord::Base.configurations
      abort unless configs.configs_for(env_name: "development").map(&:name) == ["primary"]
      abort unless configs.configs_for(name: "cable", include_hidden: true).replica?
      %w[queue cable].each do |name|
        ActiveRecord::Base.establish_connection(name.to_sym)
        abort unless Resource.pluck(:token) == ["keep"]
      end
    APP
    reject(/enables database tasks/, *command, CURRENT, env: env.merge("QUEUE_DATABASE_URL" => "#{@url}?database_tasks=true"))
    reject(/replica protection/, *command, CURRENT, env: env.merge("CABLE_DATABASE_URL" => "#{@url}?replica=false"))
    reject(/replica protection/, @linked, "db:prepare", script: "bin/rails", env: { "CABLE_DATABASE_URL" => "postgresql:///?replica=false" })
  end

  def test_rails_and_rake_tasks_fail_before_modifying_any_database
    create(database("development"), token: "local")
    create(database("test"), "test", token: "test")
    File.write(File.join(@linked, "db/seeds.rb"), 'Resource.update_all(token: "seeded")')
    File.write(File.join(@linked, "db/schema.rb"), 'ActiveRecord::Schema[8.0].define { drop_table :resources }')
    File.write(File.join(@linked, "db/migrate/001_change_resources.rb"), <<~RUBY)
      class ChangeResources < ActiveRecord::Migration[8.0]
        def change
          drop_table :resources
        end
      end
    RUBY
    env = @env.merge("RAILTREE_ALLOW_DATABASE_URLS" => "1")
    original = snapshot
    %w[db:prepare db:create db:drop db:reset db:migrate db:seed db:schema:load db:test:prepare].each do |task|
      reject(/Usage:/, @linked, COMMAND, task)
      reject(/Worktree database/, @linked, task, script: "bin/rails", env:)
      assert_equal original, snapshot
    end
    reject(/Worktree database/, @linked, "db:drop:queue", script: "bin/rails", env: { "QUEUE_DATABASE_URL" => @url })
    reject(/Worktree database/, @linked, "db:drop", script: Gem.bin_path("rake", "rake"), env:)
    reject(/Worktree database/, @linked, "db:test:prepare", script: "bin/rails", env: env.merge("RAILS_ENV" => "test"))
    reject(/Invalid database URL/, @linked, "db:drop", script: "bin/rails",
      env: { "QUEUE_DATABASE_URL" => "postgresql://user:secret-marker@bad host/db" })
    assert_equal original, snapshot
  end

  def test_no_management_in_the_overridden_process_even_for_a_secondary_role
    original = snapshot
    env = { "QUEUE_DATABASE_URL" => @url }
    command = [ @linked, COMMAND, "--roles=queue", "runner" ]
    run_ok(*command, <<~'APP', env:)
      require "railtree/database_cloner"
      require "railtree/seeded_template"
      [
        -> { Railtree::DatabaseCloner.new.run },
        -> { Railtree::SeededTemplate.new.run("refresh") },
        -> { Railtree::Databases.reset! },
        -> { Railtree::Databases.new(Railtree.identity).register_setup },
        -> { Railtree::Registry.new(Railtree.current, Railtree.config).run("archive") },
        -> { Rails.application.load_tasks }
      ].each do |operation|
        operation.call
        abort "expected rejection"
      rescue Railtree::Error => error
        raise unless error.message.include?("disabled with database URL overrides")
      end
    APP
    FileUtils.mkdir_p(File.join(@linked, "config/initializers"))
    File.write(File.join(@linked, "config/initializers/prepare.rb"), "Rails.application.load_tasks\nRake::Task['db:prepare'].invoke")
    reject(/disabled with database URL overrides/, *command, CURRENT, env:)
    assert_equal original, snapshot
  end

  def test_setup_archive_and_prune_reject_target_urls_before_callbacks_or_registration
    create(database("development"), token: "local")
    create(database("development", nil), token: "main")
    register_linked
    env = @env.merge("CALLBACK" => "yes", "PREPARE_CLONE" => "yes")
    original = snapshot
    registry = @store.registry_path
    records = File.read(registry)

    [ [ "hook" ], [ "setup" ], [ "reset" ], [ "setup", "--strategy=clone" ], [ "setup", "--strategy=seeded" ], [ "archive" ] ].each do |action|
      reject(/connection details only/, @linked, *action, env:)
      reject(/Usage:|invalid option/, @linked, COMMAND, *action)
    end
    write_config(@linked, "name" => @app, "database" => { "prune" => true, "strategy" => "seeded" })
    [ [ "template", "refresh" ], [ "template", "remove" ], [ "template", "status" ], [ "reset" ], [ "setup" ] ].each do |action|
      reject(/connection details only/, @linked, *action, env: { "QUEUE_DATABASE_URL" => @url })
    end
    write_config(@linked, "name" => @app, "setup" => { "command" => [ "bin/setup", "--skip-server" ] }, "database" => { "prune" => true })
    reject(/connection details only/, @linked, "setup", env:)
    refute File.exist?(Railtree::Setup.marker_path(@tree, config))
    assert_equal records, File.read(registry)
    remove_linked
    reject(/connection details only/, @main, "prune", env:)
    assert_equal records, File.read(registry)
    assert_equal original, snapshot
    refute File.exist?(@events)
    run_ok(@main, "prune", env: { "CALLBACK" => "yes" })
    assert_equal "local\n", File.read(@events)
    refute_includes names, database("development")
    assert_includes names, @scratch
  end

  private
    def snapshot
      inventory = @admin.exec("SELECT datname, oid, datallowconn FROM pg_database ORDER BY datname").values
      records = [ @scratch, database("development"), database("development", nil), database("test") ].intersection(names).to_h do |name|
        [ name, connection(name) { |db| db.exec("SELECT token FROM resources").values } ]
      end
      [ inventory, records ]
    end

    def reject(pattern, *args, env: @env, **options)
      output, status = run_app(*args, env:, **options)
      refute_includes output, "secret-marker"
      refute status.success?, output
      assert_match pattern, output
    end
end
