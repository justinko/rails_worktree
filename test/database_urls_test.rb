require "test_helper"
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
    code = <<~'APP'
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
    expected = [ @scratch, jobs, database("development_cable"), database("development") ]
    output = run_ok(@linked, COMMAND, "--roles=primary,queue", "runner", code, "archive", env:)
    assert_equal expected, output.lines.map(&:strip)

    allow_native("primary", "queue")
    env["PRIMARY_DATABASE_URL"] = "#{@url}?password=secret-marker"
    output = run_ok(@linked, "runner", code, "archive", script: "bin/rails", env:)
    refute_includes output, "secret-marker"
    assert_equal [ "Railtree: database URL overrides active for primary, queue", *expected ], output.lines.map(&:strip)
    assert_equal database("development"), run_ok(@linked, "runner", CURRENT, script: "bin/rails").strip
    refute File.exist?(@events)
    refute File.exist?(@store.setup_marker_path)
  end

  def test_native_notice_goes_to_stderr_even_with_ruby_warnings_disabled
    allow_native("primary")
    env = { "DATABASE_URL" => "#{@url}?password=secret-marker", "RUBYOPT" => "-W0" }
    script = '$stdout.reopen("runner-output", "w"); load "bin/rails"'
    notice = run_ok(@linked, script, "runner", CURRENT, script: "-e", env:)
    assert_equal @scratch, File.read(File.join(@linked, "runner-output")).strip
    assert_equal "Railtree: database URL overrides active for primary\n", notice
  end

  def test_bundler_children_do_not_restore_consumed_urls
    allow_native("primary", "queue")
    create(database("development"))
    create(database("development_queue"))
    env = { "PRIMARY_DATABASE_URL" => @url, "DATABASE_URL" => "postgresql:///ignored",
      "QUEUE_DATABASE_URL" => @url, "UNUSED_DATABASE_URL" => "untouched" }
    code = <<~'APP'
      gemfile = Bundler.default_gemfile.to_s
      child = <<~'CHILD'
        abort unless ENV.fetch("UNUSED_DATABASE_URL") == "untouched"
        puts ActiveRecord::Base.connection.current_database
        ActiveRecord::Base.establish_connection(:queue)
        puts ActiveRecord::Base.connection.current_database
      CHILD
      %i[with_unbundled_env with_original_env].each do |method|
        Bundler.public_send(method) do
          system({ "BUNDLE_GEMFILE" => gemfile }, "bin/rails", "runner", child, exception: true)
        end
      end
      puts ActiveRecord::Base.connection.current_database
    APP
    expected = [ database("development"), database("development_queue") ] * 2 + [ @scratch ]
    native = run_ok(@linked, "runner", code, script: "bin/rails", env:)
    assert_equal [ "Railtree: database URL overrides active for primary, queue", *expected ], native.lines.map(&:strip)
    explicit = run_ok(@linked, COMMAND, "--roles=primary,queue", "runner", code, env:)
    assert_equal expected, explicit.lines.map(&:strip)
  end

  def test_frozen_bundler_snapshot_rejects_an_override_before_running_code
    allow_native("primary")
    script = 'Bundler::ORIGINAL_ENV.freeze; load "bin/rails"'
    reject(/Cannot clear database URLs from Bundler/, @linked, script, "runner", CURRENT, script: "-e",
      env: { "DATABASE_URL" => "#{@url}?password=secret-marker" })
  end

  def test_native_command_with_symlinked_railties
    allow_native("primary")
    File.symlink(Gem.loaded_specs.fetch("railties").full_gem_path, File.join(@linked, "railties"))
    script = <<~'RUBY'
      root = File.expand_path("railties")
      Gem.loaded_specs.fetch("railties").define_singleton_method(:full_gem_path) { root }
      load "bin/rails"
    RUBY
    output = run_ok(@linked, script, "runner", CURRENT, script: "-e", env: @env)
    assert_equal @scratch, output.lines.last.strip
    reject(/Worktree database/, @linked, script, "routes", script: "-e")
    File.unlink(File.join(@linked, "railties"))
    reject(/Worktree database/, @linked, script, "runner", CURRENT, script: "-e")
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

  def test_native_overrides_are_unavailable_to_other_rails_commands
    allow_native("primary")
    reject(/Worktree database/, @linked, "routes", script: "bin/rails")
    FileUtils.mkdir_p(File.join(@linked, "test"))
    File.write(File.join(@linked, "test/boot_test.rb"), "require_relative '../config/environment'\n")
    reject(/Worktree database/, @linked, "test", "test/boot_test.rb", script: "bin/rails")
  end

  def test_direct_rack_boot_uses_only_server_roles
    write_config(@linked, "name" => @app, "database" => { "url_overrides" => ["queue"], "server_url_overrides" => ["primary"] })
    File.write(File.join(@linked, "config.ru"), <<~'RACK')
      require_relative "config/environment"
      run lambda { |env|
        abort if ENV["DATABASE_URL"] || Bundler.original_env["DATABASE_URL"]
        abort if ActiveRecord::Base.connection_db_config.database_tasks?
        [200, {}, [ActiveRecord::Base.connection.current_database]]
      }
    RACK
    launcher = <<~'RUBY'
      require "rack"
      app = Rack::Builder.parse_file(ARGV.fetch(0))
      puts Rack::MockRequest.new(app).get("/").body
    RUBY
    ["config.ru", File.join(@linked, "config.ru")].each do |path|
      output = run_ok(@linked, launcher, path, script: "-e", env: @env)
      assert_equal ["Railtree: database URL overrides active for primary", @scratch], output.lines.map(&:strip)
    end
    reject(/Worktree database/, @linked, launcher, "config.ru", script: "-e", env: { "QUEUE_DATABASE_URL" => @url })
    reject(/Worktree database/, @linked, "runner", CURRENT, script: "bin/rails")
    allow_native("primary")
    reject(/Worktree database/, @linked, launcher, "config.ru", script: "-e")
  end

  def test_server_overrides_require_a_development_server_boot
    write_config(@linked, "name" => @app, "database" => { "server_url_overrides" => ["primary"] })
    File.write(File.join(@linked, "config.ru"), 'require_relative "config/environment"; run Rails.application')
    File.write(File.join(@linked, "config/config.ru"), 'require_relative "environment"; run Rails.application')
    launcher = 'require "rack"; Rack::Builder.parse_file(ARGV.fetch(0))'
    reject(/Worktree database/, @linked, launcher, "config/config.ru", script: "-e")
    reject(/Worktree database/, @linked, 'require_relative "config/environment"', "server", "config.ru", script: "-e")
    [ { "RAILS_ENV" => "test" }, { "RAILTREE_SETUP" => "1" }, { "RAILTREE_MANAGEMENT" => "1" } ].each do |flags|
      reject(/Worktree database/, @linked, launcher, "config.ru", script: "-e", env: @env.merge(flags))
    end
    reject(/connection details only/, @linked, "up")
  end

  def test_rails_server_does_not_use_console_roles_or_test_overrides
    # Stop even if boot unexpectedly succeeds, before starting a listener.
    File.write(File.join(@linked, "config.ru"), 'require_relative "config/environment"; abort "unexpected server boot"')
    allow_native("primary")
    reject(/Worktree database/, @linked, "server", script: "bin/rails")
    write_config(@linked, "name" => @app, "database" => { "server_url_overrides" => ["primary"] })
    reject(/Worktree database/, @linked, "s", "-e", "test", script: "bin/rails", env: @env.merge("RAILS_ENV" => nil))
  end

  def test_native_console_dbconsole_and_aliases
    allow_native("primary", "queue")
    %w[console c].each do |command|
      output = run_ok(@linked, command, script: "bin/rails", env: @env.merge("TERM" => "dumb"),
        stdin_data: "#{CURRENT}\nexit\n")
      assert_includes output, @scratch
    end
    %w[dbconsole db].each do |command|
      output = run_ok(@linked, command, "--database=queue", script: "bin/rails",
        env: { "QUEUE_DATABASE_URL" => @url }, stdin_data: "SELECT current_database();\n")
      assert_includes output, @scratch
    end
    output = run_ok(@linked, "r", "-e", "test", <<~'APP', script: "bin/rails", env: @env)
      abort unless Rails.env.test?
      abort unless ActiveRecord::Base.configurations.configs_for(env_name: "test").empty?
      abort unless ActiveRecord::Base.configurations.configs_for(env_name: "development").size == 3
      puts ActiveRecord::Base.connection.current_database
    APP
    assert_equal @scratch, output.lines.last.strip
  end

  def test_native_overrides_require_the_role_and_a_developer_command
    allow_native("primary")
    create(database("development"))
    runner = [ @linked, "runner", CURRENT ]
    queue = { "QUEUE_DATABASE_URL" => @url }
    reject(/Worktree database/, *runner, script: "bin/rails", env: @env.merge(queue))
    %w[RAILTREE_SETUP RAILTREE_MANAGEMENT].each do |key|
      reject(/Worktree database/, *runner, script: "bin/rails", env: @env.merge(key => "1"))
    end
    # A script argument or a loaded command class does not authorize an override.
    boot = 'require "rails/command"; require "rails/commands/runner/runner_command"; require_relative "config/environment"'
    reject(/Worktree database/, @linked, boot, "runner", script: "-e")

    # Explicit exec never acquires extra roles from the native allowlist.
    reject(/Worktree database/, @linked, COMMAND, "--roles=queue", "runner", CURRENT, env: @env.merge(queue))
    code = 'ActiveRecord::Base.establish_connection(:queue); ' + CURRENT
    assert_equal @scratch, run_ok(@linked, COMMAND, "--roles=queue", "runner", code, env: queue).strip
    write_config(@main, "name" => @app, "database" => { "url_overrides" => [ "primary" ] })
    assert_equal @scratch, run_ok(@main, "runner", CURRENT, script: "bin/rails", env: @env).strip
    production = @env.merge("SECRET_KEY_BASE" => SecureRandom.hex(64))
    assert_equal @scratch, run_ok(@linked, "runner", "-e", "production", CURRENT, script: "bin/rails", env: production).strip
    write_config(@linked, "name" => @app, "database" => false)
    assert_equal @scratch, run_ok(@linked, "runner", CURRENT, script: "bin/rails", env: @env).strip
  end

  def test_doctor_does_not_enable_native_overrides_in_its_internal_runner
    allow_native("primary")
    output, status = run_app(@linked, "doctor", "--json", env: @env)
    refute status.success?, output
    refute_includes output, @scratch
    errors = JSON.parse(output).fetch("checks").select { |item| item["status"] == "error" }
    assert_equal ["rails"], errors.map { |item| item["check"] }
  end

  def test_custom_setup_cannot_enable_native_overrides_in_a_child_runner
    write_config(@linked, "name" => @app, "database" => { "url_overrides" => [ "primary" ] },
      "setup" => { "command" => [ "bin/custom" ] })
    path = File.join(@linked, "bin/custom")
    File.write(path, <<~RUBY)
      #!#{RbConfig.ruby}
      ENV["DATABASE_URL"] = #{@url.inspect}
      exec "bin/rails", "runner", "abort 'runner reached'"
    RUBY
    FileUtils.chmod(0o755, path)
    reject(/Worktree database/, @linked, "setup", env: {})
    refute File.exist?(@store.setup_marker_path)
  end

  def test_native_overrides_preserve_url_validation_and_connection_only_settings
    allow_native("primary", "queue", "cable")
    create(database("development"))
    runner = [ @linked, "runner", CURRENT ]
    env = @env.merge("PRIMARY_DATABASE_URL" => "postgresql:///?username=rw_test&host=#{@socket}")
    assert_equal database("development"), run_ok(*runner, script: "bin/rails", env:).strip
    reject(/Invalid database URL/, *runner, script: "bin/rails",
      env: { "DATABASE_URL" => "postgresql://user:secret-marker@bad host/db" })
    reject(/configured adapter/, *runner, script: "bin/rails", env: { "DATABASE_URL" => "mysql2:///other" })
    reject(/exceeds 63 bytes/, *runner, script: "bin/rails", env: { "DATABASE_URL" => "postgresql:///#{'x' * 62}%C3%A9" })
    reject(/enables database tasks/, *runner, script: "bin/rails", env: { "QUEUE_DATABASE_URL" => "#{@url}?database_tasks=true" })
    yaml = File.join(@linked, "config/database.yml")
    File.write(yaml, File.read(yaml).sub("cable:", "cable:\n    replica: true"))
    reject(/replica protection/, *runner, script: "bin/rails", env: { "CABLE_DATABASE_URL" => "#{@url}?replica=false" })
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
    allow_native("primary", "queue")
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
    allow_native("queue")
    original = snapshot
    env = { "QUEUE_DATABASE_URL" => @url }
    command = [ @linked, COMMAND, "--roles=queue", "runner" ]
    operations = <<~'APP'
      require "railtree/postgresql/cloner"
      require "railtree/seeded_template"
      [
        -> { Railtree::PostgreSQL::Cloner.new.run },
        -> { Railtree::SeededTemplate.new.refresh },
        -> { Railtree::PostgreSQL::Workflow.reset! },
        -> { Railtree::PostgreSQL::Cleaner.new(Railtree.identity).register_setup },
        -> { Railtree::Registry.new(Railtree.current, Railtree.config).candidates("archive") },
        -> { Rails.application.load_tasks }
      ].each do |operation|
        operation.call
        abort "expected rejection"
      rescue Railtree::Error => error
        raise unless error.message.include?("disabled with database URL overrides")
      end
    APP
    run_ok(*command, operations, env:)
    run_ok(@linked, "runner", operations, script: "bin/rails", env:)
    FileUtils.mkdir_p(File.join(@linked, "config/initializers"))
    File.write(File.join(@linked, "config/initializers/prepare.rb"), "Rails.application.load_tasks\nRake::Task['db:prepare'].invoke")
    reject(/disabled with database URL overrides/, *command, CURRENT, env:)
    reject(/disabled with database URL overrides/, @linked, "runner", CURRENT, script: "bin/rails", env:)
    assert_equal original, snapshot
  end

  def test_setup_archive_and_prune_reject_target_urls_before_callbacks_or_registration
    allow_native("primary", "queue")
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
    refute File.exist?(@store.setup_marker_path)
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
    def allow_native(*roles)
      write_config(@linked, "name" => @app, "database" => { "prune" => true, "url_overrides" => roles })
    end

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
