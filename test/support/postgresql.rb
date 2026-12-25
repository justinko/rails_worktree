require "pg"
require "open3"

# One throwaway server per suite. Never use a developer's running cluster,
# database URLs, or default socket, even for teardown.
module PostgreSQL
  def self.start
    @socket ||= start_cluster
  end

  def self.start_cluster(options: "")
    bin = ENV.fetch("RAILTREE_PG_BIN") { IO.popen([ "pg_config", "--bindir" ], &:read).strip }
    initdb = File.join(bin, "initdb")
    return unless File.executable?(initdb)

    directory = Dir.mktmpdir("rw", "/tmp")
    data = File.join(directory, "data")
    control = File.join(bin, "pg_ctl")
    system(initdb, "-D", data, "-U", "rw_test", "--auth-local=trust", "--auth-host=reject",
      "--no-locale", "-E", "UTF8", out: File::NULL, exception: true)
    system(control, "-D", data, "-l", File.join(directory, "server.log"), "-w", "start",
      "-o", "-F -k #{directory} -p 5432 -c listen_addresses='' #{options}".strip, out: File::NULL, exception: true)
    Minitest.after_run do
      system(control, "-D", data, "-w", "stop", out: File::NULL, exception: true)
      FileUtils.remove_entry(directory)
    end
    directory
  rescue Errno::ENOENT
    nil
  end

  def setup
    super
    @inherited_pg = ENV.to_h.select { |key, _| key.start_with?("PG") }
    @inherited_pg.each_key { |key| ENV.delete(key) }
    @socket = PostgreSQL.start
    unless @socket
      message = "Install PostgreSQL server tools for integration tests"
      ENV["CI"] ? flunk(message) : skip(message)
    end
    @app = "rw_#{SecureRandom.hex(4)}"
    @tree = Railtree::GitWorktree.new(@linked)
    @registry = Railtree::Registry.new(Railtree::GitWorktree.new(@main), config)
    @store = Railtree::StateStore.new(@tree, config)
    @events = File.join(@directory, "events")
    @admin = connection("postgres")
    assert_equal File.realpath(File.join(@socket, "data")), File.realpath(@admin.exec("SHOW data_directory").getvalue(0, 0))
    write_app(@main)
    write_app(@linked)
  end

  def teardown
    @admin&.close
    ENV.update(@inherited_pg)
    super
  end

  def connection(name, &block)
    PG.connect(host: @socket, hostaddr: "", user: "rw_test", port: 5432, dbname: name, &block)
  end

  def config
    Railtree::Config.new(@main, "name" => @app, "database" => { "prune" => true })
  end

  # Tests that build databases directly also record their setup on this server.
  def register_linked(tree = @tree, roles: %w[queue cable])
    @registry.run("prune")
    server = @admin.exec("SELECT system_identifier FROM pg_control_system()").getvalue(0, 0)
    Railtree::Registry.new(tree, config).record_setup(server, roles)
  end

  def database(suffix, tree = @tree)
    [ @app, tree&.identity, suffix ].compact.join("_")
  end

  def names
    @admin.exec("SELECT datname FROM pg_database").column_values(0)
  end

  def create(name, environment = "development", token: nil, options: "")
    @admin.exec("CREATE DATABASE #{@admin.quote_ident(name)} #{options}")
    return unless environment
    connection(name) do |db|
      db.exec("CREATE TABLE schema_migrations (version varchar PRIMARY KEY)")
      db.exec("CREATE TABLE ar_internal_metadata (key text PRIMARY KEY, value text, created_at timestamp, updated_at timestamp)")
      db.exec_params("INSERT INTO ar_internal_metadata VALUES ('environment', $1)", [ environment ])
      if token
        db.exec("CREATE TABLE resources (id serial PRIMARY KEY, token text)")
        db.exec_params("INSERT INTO resources (token) VALUES ($1)", [ token ])
      end
    end
  end

  def remove_linked
    git(@main, "worktree", "remove", "--force", @linked)
  end

  def run_app(path, *args, env: {}, script: "bin/worktree", stdin_data: "")
    variables = ENV.keys.grep(/\A(?:PG|.*DATABASE_URL\z)/).to_h { |key| [ key, nil ] }
    variables.merge!("BUNDLE_GEMFILE" => File.expand_path("../../Gemfile", __dir__),
      "RAILS_ENV" => "development", "PORTLESS_URL" => "https://test.localhost", "EVENTS" => @events)
    Open3.capture2e(variables.merge(env), RbConfig.ruby, "-I", LIB, "-rbundler/setup", script, *args, chdir: path, stdin_data:)
  end

  def run_ok(...)
    output, status = run_app(...)
    assert status.success?, output
    output
  end

  def write_config(path, hash)
    File.write(File.join(path, Railtree::Config::FILE), hash.to_yaml)
  end

  def write_app(path)
    %w[bin config db/migrate].each { |dir| FileUtils.mkdir_p(File.join(path, dir)) }
    %w[queue cable].each do |role|
      File.write(File.join(path, "db/#{role}_schema.rb"), <<~SCHEMA)
        ActiveRecord::Schema[8.0].define do
          create_table :messages
        end
      SCHEMA
    end
    write_config(path, "name" => @app, "database" => { "prune" => true })
    File.write(File.join(path, "config/database.yml"), <<~YAML)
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
      test:
        <<: *default
        database: <%= Railtree.database("test") %>
      production:
        <<: *default
        database: #{@app}_production
    YAML
    File.write(File.join(path, "config/application.rb"), <<~'APP')
      require "rails"
      require "active_record/railtie"
      require "action_controller/railtie"
      require "railtree"
      class Dummy < Rails::Application
        config.root = File.expand_path("..", __dir__)
        config.load_defaults Rails::VERSION::STRING.to_f
        config.eager_load = false
        config.logger = Logger.new(nil)
        config.railtree.urls = false
        config.railtree.seeded_template_safe_to_copy = ENV["SAFE_SEEDS"] == "yes" ? true : ENV["SAFE_SEEDS"]
        if ENV["PREPARE_CLONE"]
          config.railtree.prepare_primary_clone = ->(connection, target) {
            raise "wrong clone target" unless target.resource_namespace == Railtree.resource_namespace
            connection.execute("UPDATE resources SET token = 'detached'")
            raise "preparation failed" if ENV["PREPARE_CLONE"] == "fail"
            ENV["PREPARE_CLONE"] != "reject"
          }
        end
        if ENV["PROVISION"]
          config.railtree.after_setup = ->(target) {
            File.open(ENV.fetch("EVENTS"), "a") { |io| io.puts "provision #{target.resource_namespace}" }
            ENV["PROVISION"] != "fail"
          }
        end
        if ENV["CALLBACK"] == "target"
          config.railtree.before_database_drop = ->(connection, target) {
            File.open(ENV.fetch("EVENTS"), "a") { |io| io.puts "#{target.resource_namespace} #{connection.current_database}" }
          }
        elsif ENV["CALLBACK"] == "conn"
          config.railtree.before_database_drop = ->(connection, _target) {
            File.open(ENV.fetch("EVENTS"), "a") { |io| io.puts connection.select_values("SELECT token FROM resources") }
          }
        elsif ENV["CALLBACK"]
          config.railtree.before_database_drop = ->(_connection, _target) {
            File.open(ENV.fetch("EVENTS"), "a") { |io| io.puts Resource.pluck(:token) }
            raise "callback failed" if ENV["CALLBACK"] == "fail"
            Resource.update_all(token: "released")
          }
        end
      end
      class ApplicationRecord < ActiveRecord::Base
        primary_abstract_class
      end
      class Resource < ApplicationRecord
      end
    APP
    File.write(File.join(path, "config/environment.rb"), "require_relative 'application'\nRails.application.initialize!\n")
    File.write(File.join(path, "Rakefile"), "require_relative 'config/application'\nRails.application.load_tasks\n")
    File.write(File.join(path, "bin/rails"), <<~RUBY)
      #!#{RbConfig.ruby}
      $LOAD_PATH.unshift #{LIB.inspect}
      require "bundler/setup"
      APP_PATH = File.expand_path("../config/application", __dir__)
      require "rails/commands"
    RUBY
    File.write(File.join(path, "bin/worktree"), <<~RUBY)
      require "railtree/cli"
      Railtree::CLI.new(Dir.pwd).run(ARGV)
    RUBY
    File.write(File.join(path, "bin/setup"), <<~RUBY)
      #!#{RbConfig.ruby}
      abort unless ARGV.include?("--skip-server")
      File.open(ENV.fetch("EVENTS"), "a") { |io| io.puts "setup" }
      exec "bin/rails", "db:prepare"
    RUBY
    FileUtils.chmod(0o755, Dir[File.join(path, "bin/*")])
  end
end
