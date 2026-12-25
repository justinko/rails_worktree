require "test_helper"

class ConfigTest < Minitest::Test
  include RepositoryFixture

  def test_defaults_and_nested_schema
    config = Railtree::Config.new(@linked, "name" => "shop")
    assert_equal "shop", config.name
    assert_equal "worktree", config.hostname
    assert_equal false, config.portless?
    assert_equal [ 10_000, 29_999 ], config.port_range
    assert_nil config.server_command
    assert_nil config.setup_command
    assert_equal [ "config/master.key" ], config.link_files
    assert_equal false, config.require_master_key?
    assert_equal false, config.seed?
    assert_equal [], config.notes
    assert_equal true, config.database?
    assert_equal "fresh", config.database_strategy
    assert_equal false, config.prune?
    assert_equal [], config.external_databases
    assert_equal [], config.url_overrides
    assert_equal [], config.clone_roles
    assert_equal "fail", config.clone_on_busy
    assert_equal "db/seeds.rb", config.template_seed_file
    assert_equal 3, config.template_cache_size
  end

  def test_shared_localhost_requires_an_explicit_setting
    tree = Railtree::GitWorktree.new(@linked)
    config = Railtree::Config.new(@linked, "name" => "shop", "server" => { "hostname" => "localhost" })
    assert_equal "localhost", URI(config.url(tree)).host
  end

  def test_database_url_overrides_require_a_list_of_role_names
    config = ->(roles) do
      Railtree::Config.new(@linked, "name" => "shop", "database" => { "url_overrides" => roles })
    end
    assert_equal %w[primary queue], config.call(%w[primary queue primary]).url_overrides
    assert_empty Railtree::Config.new(@linked, "name" => "shop", "database" => false).url_overrides
    [ true, nil, "primary", [ 1 ], [ "" ], [ "QUEUE" ], [ "bad-role" ] ].each do |roles|
      error = assert_raises(Railtree::Error) { config.call(roles) }
      assert_includes error.message, "database.url_overrides"
    end
  end

  def test_copy_uploads_defaults_to_enabled_only_for_primary_clones
    path = File.join(@linked, Railtree::Config::FILE)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "name: shop\n")
    refute Railtree::Config.load(@linked).copy_uploads?
    assert Railtree::Config.load(@linked, strategy: "clone").copy_uploads?
    refute Railtree::Config.load(@linked, strategy: "seeded").copy_uploads?

    config = ->(options) do
      Railtree::Config.new(@linked, "name" => "shop", "database" => { "strategy" => "clone", "clone" => options })
    end
    assert config.call({}).copy_uploads?
    refute config.call("roles" => [ "queue" ]).copy_uploads?
    refute config.call("copy_uploads" => false).copy_uploads?
    assert_raises(Railtree::Error) { config.call("copy_uploads" => "false") }
  end

  def test_invalid_service_and_isolation_settings
    [ { "isolation" => { "cache" => "true" } }, { "isolation" => { "cable" => true } },
      { "server" => { "hostname" => "invalid" } }, { "server" => { "services" => %w[web-ui web_ui] } },
      { "server" => { "services" => ["invalid name"] } } ].each do |settings|
      assert_raises(Railtree::Error) { Railtree::Config.new(@linked, settings.merge("name" => "shop")) }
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
      error = assert_raises(Railtree::Error) { Railtree::Config.new(@linked, settings) }
      assert_includes error.message, "Unknown"
    end
  end

  def test_validates_booleans_port_range_and_cache_size
    [
      { "name" => "shop", "server" => { "portless" => "true" } },
      { "name" => "shop", "server" => { "port_range" => [ 80, 90 ] } },
      { "name" => "shop", "server" => { "port_range" => [ 20_000, 10_000 ] } },
      { "name" => "shop", "database" => { "prune" => "false" } },
      { "name" => "shop", "database" => { "strategy" => "seeded", "seeded" => { "cache_size" => 0 } } },
      { "name" => "shop", "database" => { "strategy" => "seeded", "seeded" => { "cache_size" => 99 } } }
    ].each do |settings|
      assert_raises(Railtree::Error) { Railtree::Config.new(@linked, settings) }
    end
  end

  def test_secondary_service_ports_are_deterministic_and_distinct_from_primary
    config = Railtree::Config.new(@linked, "name" => "shop", "server" => { "port_range" => [ 20_000, 20_999 ] })
    tree = Railtree::GitWorktree.new(@linked)
    primary = config.port(tree)
    assert_includes 20_000..20_999, primary
    %i[vite cable].each do |service|
      port = config.port(tree, service:)
      assert_includes 20_000..20_999, port
      refute_equal primary, port
      assert_equal port, config.port(tree, service: service.to_s)
    end
  end

  def test_explicit_seeded_seed_file_is_independent_of_setup_seed
    config = Railtree::Config.new(@linked,
      "name" => "shop",
      "setup" => { "seed" => false },
      "database" => { "strategy" => "seeded", "seeded" => { "seed_file" => "db/catalog_seeds.rb", "cache_size" => 5 } }
    )
    assert_equal false, config.seed?
    assert_equal "db/catalog_seeds.rb", config.template_seed_file
    assert config.custom_template_seed_file?
    assert_equal 5, config.template_cache_size
  end
end
