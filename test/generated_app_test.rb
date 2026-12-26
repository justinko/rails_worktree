require "test_helper"
require "open3"
require_relative "support/postgresql"
require_relative "support/concurrent_app"

# Exercise real Rails templates, including bin/setup and the generator's
# bin/worktree, using the current test bundle instead of downloading one per app.
class GeneratedAppTest < Minitest::Test
  include RepositoryFixture
  include ConcurrentApp

  def test_stock_sqlite
    generate(reject_clone: true)
    refute_includes @install_output, "PostgreSQL detected"
    prepare
    assert File.file?(File.join(@linked, "storage/development.sqlite3"))
    assert File.file?(File.join(@linked, "storage/test.sqlite3"))
    refute File.exist?(File.join(@main, "storage/development.sqlite3"))
    run_ok(@linked, "bin/rails", "db:migrate")
    report = JSON.parse(run_ok(@linked, "bin/worktree", "doctor", "--json", "--strict"))
    assert_equal 0, report.fetch("errors")
    assert_equal 0, report.fetch("warnings")
    assert_empty %w[development test hostname session cache checkout] - report.fetch("checks").map { |item| item["check"] }
  end

  def test_doctor_rejects_a_redirected_active_primary
    generate
    File.write(File.join(@linked, "config/initializers/redirect.rb"), <<~'RUBY')
      ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: "../shared.sqlite3")
    RUBY
    checks = database_checks(@linked, success: false)
    assert_equal ["error"], checks.map { |item| item["status"] }
    assert_includes checks.first.fetch("message"), "active primary"
  end

  def test_doctor_checks_managed_roles_even_with_an_external_database
    generate
    File.write(File.join(@linked, "config/railtree.yml"), "name: main\ndatabase:\n  external: [reporting]\n")
    File.write(File.join(@linked, "config/database.yml"), <<~YAML)
      development:
        primary:
          adapter: sqlite3
          database: storage/development.sqlite3
        reader:
          adapter: sqlite3
          database: storage/development.sqlite3
          replica: true
        reporting:
          adapter: sqlite3
          database: ../reporting.sqlite3
          database_tasks: false
    YAML
    checks = database_checks(@linked, success: true)
    assert_equal %w[pass warn], checks.map { |item| item["status"] }.sort
    %w[primary reader].each do |role|
      File.write(File.join(@linked, "config/initializers/redirect.rb"), <<~RUBY)
        settings = ActiveRecord::Base.configurations.configs_for(env_name: "development", include_hidden: true)
        roles = settings.to_h { |db| [db.name, db.configuration_hash.dup] }
        roles.fetch("#{role}")[:database] = "../shared.sqlite3"
        ActiveRecord::Base.configurations = { "development" => roles }
        ActiveRecord::Base.establish_connection(:development)
      RUBY
      checks = database_checks(@linked, success: false)
      assert_equal %w[error warn], checks.map { |item| item["status"] }.sort
    end
  end

  def test_doctor_accepts_sqlite_in_a_sibling_directory_inside_the_checkout
    generate
    app = File.join(@linked, "web")
    Dir.mkdir(app)
    Dir.children(@linked).each do |name|
      FileUtils.mv(File.join(@linked, name), app) unless %w[.git web].include?(name)
    end
    File.write(File.join(app, "config/database.yml"), <<~YAML)
      development:
        adapter: sqlite3
        database: ../db/development.sqlite3
      test:
        adapter: sqlite3
        database: ../db/test.sqlite3
    YAML
    checks = database_checks(app, success: true)
    assert_equal ["pass"], checks.map { |item| item["status"] }
  end

  def test_api_without_active_record
    generate("--api", "--skip-active-record", reject_clone: true)
    refute_includes @install_output, "PostgreSQL detected"
    assert_equal false, YAML.safe_load_file(File.join(@main, "config/railtree.yml")).fetch("database")
    prepare
    run_ok(@linked, "bin/rails", "runner", 'abort if defined?(ActiveRecord::Base) || Rails.application.middleware.any? { |m| m.name.include?("Session::") }')
  end

  def test_postgresql
    socket = PostgreSQL.start
    skip "PostgreSQL tools unavailable" unless socket
    generate("--database=postgresql", connection: "host: #{socket}\n  username: rw_test\n  port: 5432")
    assert_includes @install_output, "PostgreSQL detected"
    assert_includes @install_output, "set database.strategy: clone in config/railtree.yml"
    refute YAML.safe_load_file(File.join(@main, "config/railtree.yml")).key?("database")
    setup = prepare
    # Boot the generated app in the launcher's process, using its real Bundler.require.
    output = run_ok(@linked, RbConfig.ruby, "-e", <<~'RUBY')
      require "bundler/setup"
      require "railtree/server"
      ENV["PORT"] = Railtree.port.to_s
      require_relative "config/environment"
      puts JSON.generate([ENV.fetch("PORT"), Rails.application.routes.default_url_options.fetch(:port),
        ActiveRecord::Base.connection.current_database])
    RUBY
    port, route_port, database = JSON.parse(output.lines.last)
    assert_includes setup, "App URL: http://#{Railtree::GitWorktree.new(@linked).service_name("main")}.localhost:#{port}"
    assert_equal port.to_i, route_port
    identity = Railtree::GitWorktree.new(@linked).identity
    assert_equal "main_#{identity}_development", database
    @env["PRIMARY_DATABASE_URL"] = "postgresql:///main_#{identity}_test"
    output = run_ok(@linked, "bin/worktree", "exec", "runner", <<~'RUBY')
      puts JSON.generate([ActiveRecord::Base.connection.current_database, Rails.env,
        Rails.application.routes.default_url_options.fetch(:port), Railtree.suffixed(:session_id).to_s])
    RUBY
    assert_equal [ "main_#{identity}_test", "development", route_port, "session_id_#{identity}" ], JSON.parse(output.lines.last)
    allow_native_primary
    output = run_ok(@linked, "bin/rails", "runner", "puts ActiveRecord::Base.connection.current_database")
    assert_equal "main_#{identity}_test", output.lines.last.strip
    check_server_overrides("main_#{identity}_test")
    @env.delete("PRIMARY_DATABASE_URL")
    check_server_databases
  end

  def test_postgresql_clone_install_with_stock_database_configuration
    socket = PostgreSQL.start
    skip "PostgreSQL tools unavailable" unless socket
    generate("--database=postgresql", install: [ "--database-strategy=clone" ], connection: "host: #{socket}\n  username: rw_test\n  port: 5432")
    refute_includes @install_output, "PostgreSQL detected"
    refute_includes run_ok(@main, "bin/rails", "generate", "railtree:install"), "PostgreSQL detected"
    File.write(File.join(@main, "db/schema.rb"), "ActiveRecord::Schema[8.0].define { create_table(:notes) { |t| t.string :title } }")
    run_ok(@main, "bin/rails", "db:prepare")
    run_ok(@main, "bin/rails", "runner", %q{ActiveRecord::Base.connection.execute("INSERT INTO notes (title) VALUES ('example')")})

    output = run_ok(@linked, "bin/worktree", "setup")
    assert_includes output, "Copied main_development to main_"
    assert_equal "example", run_ok(@linked, "bin/rails", "runner",
      'puts ActiveRecord::Base.connection.select_value("SELECT title FROM notes")').lines.last.strip
  end

  def test_postgresql_clone_copies_real_active_storage_attachments
    socket = PostgreSQL.start
    skip "PostgreSQL tools unavailable" unless socket
    generate("--database=postgresql", "--no-skip-active-storage", "--no-skip-active-job",
      install: [ "--database-strategy=clone", "--app-name=library" ],
      connection: "host: #{socket}\n  username: rw_test\n  port: 5432")
    [ @main, @linked ].each do |root|
      path = File.join(root, "config/database.yml")
      File.write(path, File.read(path).gsub("main_development", "library_development").gsub("main_test", "library_test"))
      File.write(File.join(root, "app/models/book.rb"), "class Book < ApplicationRecord; has_one_attached :cover; end")
    end
    run_ok(@main, "bin/rails", "active_storage:install")
    run_ok(@main, "bin/rails", "db:prepare")
    run_ok(@main, "bin/rails", "runner", <<~'RUBY')
      ActiveRecord::Base.connection.create_table(:books)
      Book.create!.cover.attach(io: StringIO.new("first edition"), filename: "cover.txt", content_type: "text/plain")
    RUBY
    File.write(File.join(@main, "storage/development.sqlite3"), "unrelated")
    output = run_ok(@linked, "bin/worktree", "setup")
    assert_includes output, "Copied 1 local upload (13 bytes)"
    refute File.exist?(File.join(@linked, "storage/development.sqlite3"))
    run_ok(@linked, "bin/rails", "runner", <<~'RUBY')
      cover = Book.first.cover
      abort unless cover.download == "first edition"
      cover.purge
      abort if Book.first.cover.attached?
    RUBY
    run_ok(@main, "bin/rails", "runner", 'abort unless Book.first.cover.download == "first edition"')
  end

  def test_seeded_install_uses_stock_postgresql_setup_without_a_main_database
    socket = PostgreSQL.start
    skip "PostgreSQL tools unavailable" unless socket
    generate("--database=postgresql", install: [ "--database-strategy=seeded" ],
      connection: "host: #{socket}\n  username: rw_test\n  port: 5432")
    File.write(File.join(@linked, "db/schema.rb"), "ActiveRecord::Schema[8.0].define { create_table :notes }")
    File.write(File.join(@linked, "db/seeds.rb"), <<~RUBY)
      ActiveRecord::Base.connection.execute("INSERT INTO notes DEFAULT VALUES") if Rails.env.development?
    RUBY
    output = run_ok(@linked, "bin/worktree", "setup")
    assert_includes output, "Built seeded template"
    assert_equal "1", run_ok(@linked, "bin/rails", "runner",
      'puts ActiveRecord::Base.connection.select_value("SELECT count(*) FROM notes")').lines.last.strip
  end

  def test_mysql
    with_mysql do |socket|
      generate("--database=trilogy", connection: "socket: #{socket}\n  username: root", reject_clone: true)
      refute_includes @install_output, "PostgreSQL detected"
      prepare
      check_server_databases
      @env["RAILS_ENV"] = "development"
      @env["DATABASE_URL"] = "trilogy://replica.example.test/reporting"
      # Inspect the adapter inputs without contacting a network server.
      run_ok(@linked, "bin/worktree", "exec", "runner", <<~'RUBY')
        config = ActiveRecord::Base.connection_db_config.configuration_hash
        abort unless config[:host] == "replica.example.test" && !config[:socket]
        abort unless ActiveRecord::Base.configurations.configs_for(env_name: "test").first.configuration_hash[:socket]
      RUBY
      target = "main_#{Railtree::GitWorktree.new(@linked).identity}_test"
      @env["DATABASE_URL"] = "trilogy:///#{target}"
      output = run_ok(@linked, "bin/worktree", "exec", "runner", "puts ActiveRecord::Base.connection.current_database")
      assert_equal target, output.lines.last.strip
      allow_native_primary
      output = run_ok(@linked, "bin/rails", "runner", "puts ActiveRecord::Base.connection.current_database")
      assert_equal target, output.lines.last.strip
      @env["DATABASE_URL"] = "trilogy://replica.example.test/reporting"
      run_ok(@linked, "bin/rails", "runner", <<~'RUBY')
        config = ActiveRecord::Base.connection_db_config.configuration_hash
        abort unless config[:host] == "replica.example.test" && !config[:socket] && config[:database_tasks] == false
      RUBY
    end
  end

  private
    def check_server_overrides(expected)
      require "net/http"
      File.write(File.join(@linked, "config/routes.rb"), <<~'RUBY')
        Rails.application.routes.draw do
          get "/database", to: ->(env) { [200, {}, [ActiveRecord::Base.connection.current_database]] }
        end
      RUBY
      File.write(File.join(@linked, "bin/rack-server"), <<~'RUBY')
        require "bundler/setup"
        ARGV.replace(["--no-config", "-b", "tcp://127.0.0.1:#{ENV.fetch('PORT')}", "config.ru"])
        load Gem.bin_path("puma", "puma")
      RUBY
      @servers = {}
      path = File.join(@linked, Railtree::Config::FILE)
      config = YAML.safe_load_file(path)
      config["database"] = { "server_url_overrides" => ["primary"] }
      [%w[bin/rails server -b 127.0.0.1], %w[bin/rails s -b 127.0.0.1], [RbConfig.ruby, "bin/rack-server"]].each do |command|
        config["server"]["command"] = command
        File.write(path, config.to_yaml)
        port = URI(start_app(@linked)).port
        response = Net::HTTP.new("127.0.0.1", port, nil).get("/database")
        assert_equal expected, response.body, command.inspect
      ensure
        stop_app(@servers.delete(@linked)) if @servers.key?(@linked)
      end
    end

    def database_checks(root, success:)
      output, status = Open3.capture2e(@env, "bin/worktree", "doctor", "--json", chdir: root)
      assert_equal success, status.success?, output
      refute_includes output, "shared.sqlite3"
      JSON.parse(output).fetch("checks").select { |item| item["check"] == "development" }
    end

    def allow_native_primary
      path = File.join(@linked, Railtree::Config::FILE)
      config = YAML.safe_load_file(path)
      config["database"] = { "url_overrides" => [ "primary" ] }
      File.write(path, config.to_yaml)
    end

    def generate(*options, connection: nil, install: [], reject_clone: false)
      @env = ENV.keys.grep(/\A(?:PG|MYSQL|.*DATABASE_URL\z)/).to_h { |key| [ key, nil ] }
      @env.merge!("RAILS_ENV" => "development", "RAILS_MASTER_KEY" => nil, "PORT" => nil,
        "PORTLESS_URL" => nil, "BUNDLE_GEMFILE" => Bundler.default_gemfile.to_s)
      run_ok(@directory, RbConfig.ruby, Gem.bin_path("railties", "rails"), "new", "main",
        "--minimal", "--skip-bundle", "--skip-git", "--skip-bootsnap", "--skip-asset-pipeline", *options)
      if connection
        path = File.join(@main, "config/database.yml")
        yaml = File.read(path).gsub(/^  (host|socket|username|password|port):.*\n/, "")
        File.write(path, yaml.sub("default: &default", "default: &default\n  #{connection}"))
      end
      original = File.read(File.join(@main, "bin/dev")) if File.exist?(File.join(@main, "bin/dev"))
      if reject_clone
        output, status = Open3.capture2e(@env, "bin/rails", "generate", "railtree:install", "--database-strategy=clone", chdir: @main)
        refute status.success?, output
        assert_includes output, "--database-strategy=clone requires PostgreSQL"
        refute File.exist?(File.join(@main, "config/railtree.yml"))
        refute File.exist?(File.join(@main, "bin/worktree"))
      end
      @install_output = run_ok(@main, "bin/rails", "generate", "railtree:install", *install)
      assert_equal original, File.read(File.join(@main, "bin/dev")) if original
      git(@main, "add", "app", "bin", "config", "config.ru", "Rakefile", "Gemfile", ":!config/master.key")
      git(@main, "add", "db") if File.directory?(File.join(@main, "db"))
      git(@main, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false",
        "commit", "-qm", "Generated app")
      git(@linked, "checkout", "--detach", "main")
    end

    def prepare
      output = run_ok(@linked, "bin/worktree", "setup")
      assert_match %r{App URL: http://[a-z0-9-]+\.main\.localhost:\d+}, output
      assert_empty run_ok(@linked, "bin/worktree", "hook")
      output
    end

    def check_server_databases
      identity = Railtree::GitWorktree.new(@linked).identity
      %w[development test].each do |env|
        @env["RAILS_ENV"] = env
        output = run_ok(@linked, "bin/rails", "runner", 'puts ActiveRecord::Base.connection.current_database')
        assert_equal "main_#{identity}_#{env}", output.lines.last.strip
      end
    end

    def run_ok(directory, *command)
      output, status = Open3.capture2e(@env, *command, chdir: directory)
      assert status.success?, "#{command.first} failed: #{output}"
      output
    end

    def with_mysql
      unless system("mysqld", "--no-defaults", "--version", out: File::NULL)
        ENV["CI"] ? flunk("MySQL server tools missing") : skip("MySQL server tools missing")
      end
      Dir.mktmpdir("rtmysql", "/tmp") do |dir|
        socket = File.join(dir, "mysql.sock")
        log = File.join(dir, "mysql.log")
        command = [ "mysqld", "--no-defaults", "--datadir=#{dir}/data", "--log-error=#{log}",
          "--socket=#{socket}", "--pid-file=#{dir}/mysql.pid", "--mysqlx=OFF", "--skip-networking" ]
        assert system(*command, "--initialize-insecure"), File.read(log)
        pid = Process.spawn(*command)
        begin
          200.times do
            break if File.socket?(socket) && File.read(log).include?("ready for connections")
            sleep 0.1
          end
          assert File.socket?(socket), File.read(log)
          yield socket
        ensure
          unless Process.waitpid(pid, Process::WNOHANG)
            Process.kill("TERM", pid)
            Process.waitpid(pid)
          end
        end
      end
    end
end
