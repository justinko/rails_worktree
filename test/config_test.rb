require "test_helper"

class ConfigTest < Minitest::Test
  include RepositoryFixture

  def test_defaults_and_nested_schema
    config = Railtree::Config.new("name" => "shop")
    assert_equal "shop", config.name
    assert_equal "worktree", config.server.hostname
    assert_equal true, config.server.worktree_hostname?
    assert_equal false, config.server.portless?
    assert_nil config.server.service_name
    assert_equal [ 10_000, 29_999 ], config.server.port_range
    assert_nil config.server.command
    assert_equal [], config.server.services
    assert_equal true, config.isolation.cache?
    assert_equal true, config.isolation.action_cable?
    assert_equal true, config.isolation.active_job?
    assert_nil config.setup.command
    assert_equal [ "config/master.key" ], config.setup.link_files
    assert_equal false, config.setup.require_master_key?
    assert_equal false, config.setup.provision?
    assert_equal false, config.setup.seed?
    assert_equal [], config.setup.notes
    assert_equal true, config.database.enabled?
    assert_equal "fresh", config.database.strategy
    assert_equal true, config.database.fresh?
    assert_equal false, config.database.copy?
    assert_equal false, config.database.prune?
    assert_equal [], config.database.external
    assert_equal [], config.database.url_overrides
    assert_equal [], config.database.server_url_overrides
    assert_nil config.database.clone
    assert_nil config.database.seeded
  end

  def test_shared_localhost_requires_an_explicit_setting
    tree = Railtree::GitWorktree.new(@linked)
    config = Railtree::Config.new("name" => "shop", "server" => { "hostname" => "localhost" })
    assert_equal "localhost", URI(config.url(tree)).host
  end

  def test_portless_service_name_is_independent_of_the_app_name
    tree = Railtree::GitWorktree.new(@main)
    server = { "portless" => true, "services" => [ "vite" ] }
    config = Railtree::Config.new("name" => "book_shop", "server" => server)
    assert_equal "book-shop", config.service_name(tree)
    %w[1 123 123app 123-app api.123app].each do |name|
      custom = Railtree::Config.new("name" => "book_shop", "server" => server.merge("service_name" => name))
      assert_equal name, custom.service_name(tree)
      assert_equal config.service_ports(tree, environment: {}), custom.service_ports(tree, environment: {})
    end

    server["service_name"] = "123app"
    assert_equal "123app", Railtree::Config.new("name" => "shop_", "server" => server).service_name(tree)
    assert_raises(Railtree::Error) { Railtree::Config.new("name" => "shop_") }
    assert_raises(Railtree::Error) { Railtree::Config.new("name" => "123app", "server" => server) }
  end

  def test_portless_service_name_limits_each_normalized_label_to_63_characters
    label = "a" * 63
    server = { "portless" => true, "service_name" => "https://api.#{label}.shop.localhost/orders" }
    config = Railtree::Config.new("name" => "shop", "server" => server)
    assert_equal "api.#{label}.shop", config.server.service_name

    server["service_name"] = "a" * 64
    error = assert_raises(Railtree::Error) { Railtree::Config.new("name" => "shop", "server" => server) }
    assert_includes error.message, "server.service_name"
    assert_includes error.message, "63 characters"
  end

  def test_invalid_portless_service_names
    [ nil, false, 123, [], "", " ", "https:///path", "a_b", "a b", "-a", "a-", ".a", "a.", "a..b", "a:80" ].each do |value|
      error = assert_raises(Railtree::Error) do
        Railtree::Config.new("name" => "shop", "server" => { "portless" => true, "service_name" => value })
      end
      assert_includes error.message, "server.service_name"
    end
    error = assert_raises(Railtree::Error) do
      Railtree::Config.new("name" => "shop", "server" => { "service_name" => "123app" })
    end
    assert_includes error.message, "server.service_name requires server.portless: true"
  end

  def test_database_url_overrides_require_a_list_of_role_names
    %w[url_overrides server_url_overrides].each do |key|
      config = ->(roles) { Railtree::Config.new("name" => "shop", "database" => { key => roles }) }
      assert_equal %w[primary queue], config.call(%w[primary queue primary]).database.public_send(key)
      assert_empty Railtree::Config.new("name" => "shop", "database" => false).database.public_send(key)
      [ true, nil, "primary", [ 1 ], [ "" ], [ "QUEUE" ], [ "bad-role" ] ].each do |roles|
        error = assert_raises(Railtree::Error) { config.call(roles) }
        assert_includes error.message, "database.#{key}"
      end
    end
  end

  def test_copy_uploads_defaults_to_enabled_only_for_primary_clones
    path = File.join(@linked, Railtree::Config::FILE)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "name: shop\n")
    assert_nil Railtree::Config.load(@linked).database.clone
    assert Railtree::Config.load(@linked, strategy: "clone").database.clone.copy_primary_uploads?
    assert_nil Railtree::Config.load(@linked, strategy: "seeded").database.clone

    config = ->(options) do
      Railtree::Config.new("name" => "shop", "database" => { "strategy" => "clone", "clone" => options })
    end
    assert config.call({}).database.clone.copy_primary_uploads?
    refute config.call("roles" => [ "queue" ]).database.clone.copy_primary_uploads?
    refute config.call("copy_uploads" => false).database.clone.copy_primary_uploads?
    assert_raises(Railtree::Error) { config.call("copy_uploads" => "false") }
  end

  def test_invalid_service_and_isolation_settings
    [ { "isolation" => { "cache" => "true" } }, { "isolation" => { "cable" => true } },
      { "server" => { "hostname" => "invalid" } }, { "server" => { "services" => %w[web-ui web_ui] } },
      { "server" => { "services" => [ "invalid name" ] } } ].each do |settings|
      assert_raises(Railtree::Error) { Railtree::Config.new(settings.merge("name" => "shop")) }
    end
  end

  def test_rejects_unknown_keys_at_every_level
    [
      { "name" => "shop", "prune" => true },
      { "name" => "shop", "clone_databases" => [ "primary" ] },
      { "name" => "shop", "server" => { "unknown" => true } },
      { "name" => "shop", "setup" => { "unknown" => true } },
      { "name" => "shop", "database" => { "unknown" => true } },
      { "name" => "shop", "database" => { "strategy" => "clone", "clone" => { "unknown" => true } } },
      { "name" => "shop", "database" => { "strategy" => "seeded", "seeded" => { "unknown" => true } } }
    ].each do |settings|
      error = assert_raises(Railtree::Error) { Railtree::Config.new(settings) }
      assert_includes error.message, "Unknown"
    end
  end

  def test_validates_booleans_port_range_cache_size_and_setup_lists
    [
      { "name" => "shop", "server" => { "portless" => "true" } },
      { "name" => "shop", "server" => { "port_range" => [ 80, 90 ] } },
      { "name" => "shop", "server" => { "port_range" => [ 20_000, 10_000 ] } },
      { "name" => "shop", "setup" => { "link_files" => "config/master.key" } },
      { "name" => "shop", "setup" => { "link_files" => nil } },
      { "name" => "shop", "setup" => { "notes" => "Start jobs" } },
      { "name" => "shop", "setup" => { "notes" => nil } },
      { "name" => "shop", "database" => { "prune" => "false" } },
      { "name" => "shop", "database" => { "strategy" => "seeded", "seeded" => { "cache_size" => 0 } } },
      { "name" => "shop", "database" => { "strategy" => "seeded", "seeded" => { "cache_size" => 99 } } }
    ].each do |settings|
      assert_raises(Railtree::Error) { Railtree::Config.new(settings) }
    end
  end

  def test_secondary_service_ports_are_deterministic_and_honor_injected_environment
    config = Railtree::Config.new("name" => "shop", "server" => { "port_range" => [ 20_000, 20_999 ], "services" => [ "vite" ] })
    tree = Railtree::GitWorktree.new(@linked)
    primary = config.port(tree, environment: {})
    assert_includes 20_000..20_999, primary
    %i[vite cable].each do |service|
      port = config.port(tree, service:, environment: {})
      assert_includes 20_000..20_999, port
      refute_equal primary, port
      assert_equal port, config.port(tree, service: service.to_s, environment: {})
    end
    assert_equal 4500, config.port(tree, environment: { "PORT" => "4500" })
    assert_equal 4600, config.port(tree, service: :vite, environment: { "VITE_PORT" => "4600" })
    assert_equal({ "vite" => 4600 }, config.service_ports(tree, environment: { "VITE_PORT" => "4600" }))
  end

  def test_explicit_seeded_seed_file_is_independent_of_setup_seed_and_parses_max_age
    config = Railtree::Config.new(
      "name" => "shop",
      "setup" => { "seed" => false },
      "database" => { "strategy" => "seeded", "seeded" => { "seed_file" => "db/catalog_seeds.rb", "cache_size" => 5, "max_age" => "12h" } }
    )
    assert_equal false, config.setup.seed?
    assert_equal "db/catalog_seeds.rb", config.database.seeded.seed_file
    assert config.database.seeded.custom_seed_file?
    assert_equal 5, config.database.seeded.cache_size
    assert_equal 43_200, config.database.seeded.max_age_seconds
    assert_nil config.database.clone
  end
end
