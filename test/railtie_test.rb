require "test_helper"

class RailtieTest < Minitest::Test
  include RepositoryFixture

  def setup
    super
    [ @main, @linked ].each { |path| write_app(path) }
  end

  def test_main_checkout_keeps_normal_names
    result = boot(@main)

    assert_equal({ "primary" => "app_development", "queue" => "app_development_queue" }, result.fetch("development"))
    assert_equal "app_test", result.fetch("test")
    assert_equal "session_id", result.fetch("cookie")
    assert_equal "Symbol", result.fetch("cookie_class")
    assert_equal "app_main_development:cache", result.fetch("namespace")
    assert_equal false, result.fetch("linked")
    assert_nil result.fetch("worktree")
  end

  def test_main_checkout_uses_explicit_port_unless_url_integration_is_disabled
    File.write(File.join(@main, "config/railtree.yml"), "name: app\n")
    result = boot(@main, "PORT" => "4100", "CUSTOM" => "1")
    expected = { "host" => "localhost", "protocol" => "http", "port" => 4100 }
    assert_equal expected.merge("script_name" => "/mail"), result.fetch("mailer_url_options")
    assert_equal expected.merge("script_name" => "/app"), result.fetch("route_url_options")

    [ { "PORT" => nil }, { "PORT" => "4100", "DISABLE_URLS" => "1" } ].each do |variables|
      result = boot(@main, variables.merge("CUSTOM" => "1"))
      assert_equal({ "script_name" => "/mail", "port" => 3000 }, result.fetch("mailer_url_options"))
      assert_equal({ "script_name" => "/app" }, result.fetch("route_url_options"))
    end
  end

  def test_linked_development_isolates_databases_cookies_namespaces_and_urls
    identity = Railtree::GitWorktree.new(@linked).identity
    result = boot(@linked, "PORTLESS_URL" => "https://review.example.test:8443")

    assert_equal({ "primary" => "app_#{identity}_development", "queue" => "app_#{identity}_development_queue" },
      result.fetch("development"))
    assert_equal "app_#{identity}_test", result.fetch("test")
    assert_equal "session_id_#{identity}", result.fetch("cookie")
    assert_equal "Symbol", result.fetch("cookie_class")
    assert_equal "app_#{identity}_development:cache", result.fetch("namespace")
    assert_equal true, result.fetch("linked")
    assert_equal "_dummy_session_#{identity}", result.fetch("session_key")
    assert_equal identity, result.fetch("worktree")
    assert_equal "app setting", result.fetch("app_worktree")
    expected = { "host" => "review.example.test", "protocol" => "https", "port" => 8443 }
    assert_equal expected, result.fetch("mailer_url_options")
    assert_equal expected, result.fetch("route_url_options")
    assert_includes result.fetch("hosts"), "review.example.test"
  end

  def test_custom_portless_name_changes_the_host_and_preserves_checkout_resources
    original = boot(@linked)
    File.write(File.join(@linked, "config/railtree.yml"), <<~YAML)
      name: app
      server:
        portless: true
        service_name: 123app
    YAML
    name = "#{original.fetch("worktree").tr("_", "-")}.123app"
    url = "https://#{name}.test:8443"
    result = boot(@linked, "PORTLESS_URL" => url, "CHECK_HOST" => "1")

    assert_equal name, result.fetch("service_name")
    assert_equal url, result.fetch("app_url")
    assert_equal "#{name}.test", result.dig("route_url_options", "host")
    assert_equal result.fetch("route_url_options"), result.fetch("mailer_url_options")
    assert_equal "pass", result.fetch("hostname_check")
    %w[development test cookie session_key namespace worktree].each do |key|
      assert_equal original.fetch(key), result.fetch(key)
    end
  end

  def test_test_environment_isolates_databases_and_namespaces_without_renaming_cookies
    identity = Railtree::GitWorktree.new(@linked).identity
    result = boot(@linked, "RAILS_ENV" => "test")

    assert_equal "app_#{identity}_test", result.fetch("test")
    assert_equal "session_id", result.fetch("cookie")
    assert_equal "app_#{identity}_test:cache", result.fetch("namespace")
  end

  def test_conflicting_database_urls_fail_without_printing_credentials
    identity = Railtree::GitWorktree.new(@linked).identity
    [ { "DATABASE_URL" => "sqlite3:shared?password=private-marker" },
      { "QUEUE_DATABASE_URL" => "sqlite3:shared?database_tasks=false" } ].each do |variables|
      output, status = boot_process(@linked, variables)

      refute status.success?
      assert_match(/Worktree database must be app_#{identity}_development/, output)
      refute_includes output, "private-marker"
    end
  end

  def test_previously_configured_linked_checkout_refuses_a_missing_configuration
    boot(@linked)
    File.unlink(File.join(@linked, Railtree::Config::FILE))
    output, status = boot_process(@linked, "RAILS_ENV" => "test")
    refute status.success?
    assert_includes output, "Restore config/railtree.yml"
  end

  def test_boots_without_a_config_file_so_the_generator_can_run
    File.delete(File.join(@main, "config/railtree.yml"))
    output, status = boot_process(@main, {})

    assert status.success?, output
    refute_includes output, "config/railtree.yml is missing"
    assert_equal "dummy_test", JSON.parse(output.lines.last).fetch("test")
  end

  def test_preserves_store_options_and_url_defaults
    result = boot(@linked, "CUSTOM" => "1")
    assert_equal "ActionDispatch::Session::CacheStore", result.fetch("store")
    assert_equal 3600, result.fetch("expiry")
    assert_equal "_custom_#{result.fetch("worktree")}", result.fetch("session_key")
    assert_equal "/mail", result.fetch("mailer_url_options").fetch("script_name")
    assert_equal "/app", result.fetch("route_url_options").fetch("script_name")
  end

  def test_disabling_mailer_urls_and_session_cookie_individually
    result = boot(@linked, "DISABLE_MAILER" => "1", "DISABLE_COOKIE" => "1", "CUSTOM" => "1")
    assert_equal({ "script_name" => "/mail", "port" => 3000 }, result.fetch("mailer_url_options"))
    assert_equal "_custom", result.fetch("session_key")
  end

  def test_session_store_from_an_application_initializer
    FileUtils.mkdir_p(File.join(@linked, "config/initializers"))
    File.write(File.join(@linked, "config/initializers/session_store.rb"), <<~RUBY)
      Rails.application.config.session_store :cookie_store, key: "_late", expire_after: 900
    RUBY
    result = boot(@linked)
    assert_equal "_late_#{result.fetch("worktree")}", result.fetch("session_key")
    assert_equal 900, result.fetch("expiry")
  end

  def test_sessionless_apps
    assert_nil boot(@linked, "DISABLE_SESSION" => "1").fetch("session_key")
    result = boot(@linked, "API_ONLY" => "1")
    refute_includes result.fetch("session_key").to_s, result.fetch("worktree")
  end

  def test_application_inflections_apply_before_autoloading
    FileUtils.mkdir_p(File.join(@linked, "config/initializers"))
    FileUtils.mkdir_p(File.join(@linked, "app/models/oauth"))
    File.write(File.join(@linked, "config/initializers/inflections.rb"), <<~RUBY)
      ActiveSupport::Inflector.inflections { |inflect| inflect.acronym "OAuth" }
    RUBY
    File.write(File.join(@linked, "app/models/oauth/profile.rb"), "class OAuth::Profile; end")

    %w[development test production].each do |environment|
      result = boot(@linked, "RAILS_ENV" => environment, "CHECK_AUTOLOAD" => "1")
      assert_equal "OAuth::Profile", result.fetch("profile")
    end
  end

  def test_a_launcher_can_read_the_port_before_rails_loads
    identity = Railtree::GitWorktree.new(@linked).identity
    result = boot(@linked, "LAUNCHER" => "server", "PORTLESS_URL" => "https://review.example.test:8443")

    assert_equal "session_id_#{identity}", result.fetch("cookie")
    assert_equal "_dummy_session_#{identity}", result.fetch("session_key")
    assert_includes 10_000...30_000, result.fetch("launcher_port")
    assert_includes 10_000...30_000, result.fetch("vite_port")
    refute_equal result.fetch("launcher_port"), result.fetch("vite_port")
    expected = { "host" => "review.example.test", "protocol" => "https", "port" => 8443 }
    assert_equal expected, result.fetch("route_url_options")
    assert_equal expected, result.fetch("mailer_url_options")
  end

  def test_early_setup_and_seeded_template_requires_leave_the_railtie_for_rails
    identity = Railtree::GitWorktree.new(@linked).identity
    %w[setup cli seeded_template].each do |launcher|
      result = boot(@linked, "LAUNCHER" => launcher)
      assert_equal "_dummy_session_#{identity}", result.fetch("session_key")
    end
  end

  def test_launcher_uses_the_main_default_and_validates_explicit_ports
    assert_equal 3000, boot(@main, "LAUNCHER" => "server").fetch("launcher_port")
    assert_equal 4100, boot(@linked, "LAUNCHER" => "server", "PORT" => "4100").fetch("launcher_port")

    output, status = boot_process(@linked, "LAUNCHER" => "server", "PORT" => "65536")
    refute status.success?, output
    assert_includes output, "PORT must be between 1 and 65535"
  end

  def test_production_and_staging_do_not_inspect_git
    %w[production staging].each do |env|
      result = boot(@linked, "RAILS_ENV" => env, "GIT_DIR" => "/nonexistent")
      assert_nil result.fetch("worktree")
      assert_equal false, result.fetch("linked")
      assert_equal "session_id", result.fetch("cookie")
      assert_equal "cache", result.fetch("namespace")
    end
  end

  def test_sqlite_cleanup_is_refused_without_loading_pg
    output, status = boot_process(@linked, "TEST_CLEANUP" => "1")
    assert status.success?, output
    assert_includes output, "Worktree cleanup supports PostgreSQL only"
  end

  private
    def write_app(path)
      FileUtils.mkdir_p(File.join(path, "config"))
      File.write(File.join(path, "config/railtree.yml"), { "name" => "app", "server" => { "portless" => true } }.to_yaml)
      File.write(File.join(path, "config/database.yml"), <<~YAML)
        development:
          primary:
            adapter: sqlite3
            database: <%= Railtree.database("development") %>
          queue:
            adapter: sqlite3
            database: <%= Railtree.database("development", "queue") %>
        test:
          adapter: sqlite3
          database: <%= Railtree.database("test") %>
        production:
          adapter: sqlite3
          database: app_production
        staging:
          adapter: sqlite3
          database: app_staging
      YAML
    end

    def boot(path, variables = {})
      output, status = boot_process(path, variables)
      assert status.success?, output
      JSON.parse(output.lines.last)
    end

    def boot_process(path, variables)
      environment = { "RAILS_ENV" => "development", "DATABASE_URL" => nil, "QUEUE_DATABASE_URL" => nil,
        "PORT" => nil, "PORTLESS_URL" => "https://app.localhost", "SECRET_KEY_BASE" => "test" }.merge(variables)
      script = <<~'RUBY'
        case ENV["LAUNCHER"]
        when "setup"
          require "railtree/setup"
        when "cli"
          require "railtree/cli"
        when "seeded_template"
          require "railtree/seeded_template"
        when "server"
          require "railtree/server"
          launcher_port = Railtree.port(root: ARGV.fetch(0))
          vite_port = Railtree.port(:vite, root: ARGV.fetch(0))
          ENV["PORT"] = launcher_port.to_s
        end
        require "rails"
        require "active_record/railtie"
        require "action_controller/railtie"
        require "action_mailer/railtie"
        require "railtree"

        class Dummy < Rails::Application
          config.root = ARGV.fetch(0)
          config.load_defaults Rails::VERSION::STRING.to_f
          config.eager_load = Rails.env.production?
          config.logger = Logger.new(nil)
          config.railtree.urls = false if ENV["DISABLE_URLS"]
          config.railtree.mailer_urls = false if ENV["DISABLE_MAILER"]
          config.railtree.session_cookie = false if ENV["DISABLE_COOKIE"]
          config.api_only = true if ENV["API_ONLY"]
          config.session_store :disabled if ENV["DISABLE_SESSION"]
          if ENV["CUSTOM"]
            config.session_store :cache_store, key: "_custom", expire_after: 3600
            config.action_mailer.default_url_options = { script_name: "/mail", port: 3000 }
            Rails.application.routes.default_url_options = { script_name: "/app" }
          end
          config.x.worktree = "app setting"
          config.x.authentication_cookie_name = Railtree.suffixed(:session_id)
          config.x.cache_namespace = Railtree.namespace("cache", separator: ":")
        end
        Rails.application.initialize!
        ActiveRecord::Base
        if ENV["TEST_CLEANUP"]
          require "railtree/postgresql/cleaner"
          begin
            Railtree::PostgreSQL::Cleaner.new(Railtree.identity).drop! { raise "unexpected drop" }
          rescue Railtree::Error => error
            puts error.message
          end
          raise "Loaded pg for SQLite" if defined?(PG)
        end

        if ENV["CHECK_HOST"]
          require "railtree/doctor"
          hostname = Railtree::Doctor.runtime.find { |item| item["check"] == "hostname" }
        end
        configurations = ActiveRecord::Base.configurations
        puts JSON.generate(
          "service_name" => (Railtree.service_name if hostname),
          "app_url" => (Railtree.app_url.to_s if hostname),
          "hostname_check" => hostname&.fetch("status"),
          "development" => configurations.configs_for(env_name: "development").to_h { |c| [ c.name, c.database ] },
          "test" => configurations.configs_for(env_name: "test").first.database,
          "profile" => (OAuth::Profile.name if ENV["CHECK_AUTOLOAD"]),
          "cookie" => Rails.application.config.x.authentication_cookie_name.to_s,
          "cookie_class" => Rails.application.config.x.authentication_cookie_name.class.name,
          "namespace" => Rails.application.config.x.cache_namespace,
          "linked" => Railtree.linked?,
          "store" => Rails.application.config.session_store.to_s,
          "expiry" => Rails.application.config.session_options&.dig(:expire_after),
          "session_key" => Rails.application.config.session_options&.dig(:key),
          "worktree" => Railtree.current&.identity,
          "launcher_port" => launcher_port,
          "vite_port" => vite_port,
          "app_worktree" => Rails.application.config.x.worktree,
          "mailer_url_options" => ActionMailer::Base.default_url_options,
          "route_url_options" => Rails.application.routes.default_url_options,
          "hosts" => Rails.application.config.hosts.map(&:to_s))
      RUBY
      output = IO.popen([ environment, RbConfig.ruby, "-I", LIB, "-rbundler/setup", "-e", script, path ],
        chdir: File.expand_path("..", __dir__), err: [ :child, :out ], &:read)
      [ output, $? ]
    end
end
