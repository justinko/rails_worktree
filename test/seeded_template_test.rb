require "test_helper"
require "railtree/registry"
require "timeout"
require_relative "support/postgresql"

class SeededTemplateTest < Minitest::Test
  include RepositoryFixture
  include PostgreSQL

  def setup
    super
    configure(@linked)
    @target = database("development")
    @source = database("development", nil)
    @template = "railtree_template_#{Digest::SHA256.hexdigest(File.join(@tree.common_dir, @app))[0, 24]}"
  end

  def test_primary_is_seeded_once_and_never_copies_development_records
    create(@source, token: "source")
    out = run_ok(@linked, "hook")
    assert_includes out, "Built seeded template"
    assert_includes out, "Copied #{@template}"
    assert_equal [ "seeded" ], tokens(@target)
    assert_equal [ "source" ], tokens(@source)
    refute table?(database("development_queue"), "resources")
    refute table?(database("development_cable"), "resources")
    assert_equal [], tokens(database("test"))
    assert_equal "f", @admin.exec_params("SELECT datallowconn FROM pg_database WHERE datname = $1", [ @template ]).getvalue(0, 0)
    connection(@target) { |db| db.exec("UPDATE resources SET token = 'edited'") }
    assert_empty run_ok(@linked, "hook")
    refute_includes run_ok(@linked, "setup"), "Copied "
    assert_equal [ "edited" ], tokens(@target)
    run_ok(@linked, "archive")
    assert_includes names, @template
    assert_includes run_ok(@linked, "setup"), "Copied #{@template}"
    assert_equal [ "seeded" ], tokens(@target)
  end

  def test_reused_path_validates_seeded_reset_before_cleanup_without_bin_setup
    register_linked
    create(@target, token: "previous")
    remove_linked
    git(@main, "worktree", "add", "--detach", @linked)
    write_app(@linked)
    File.unlink(File.join(@linked, "bin/setup"))
    configure(@linked, seeded: { "dependencies" => [ "missing.yml" ] })
    output, status = run_app(@linked, "reset")
    refute status.success?, output
    assert_includes output, "missing.yml"
    assert_equal [ "previous" ], tokens(@target)

    configure(@linked)
    run_ok(@linked, "reset")
    assert_equal [ "seeded" ], tokens(@target)
  end

  def test_ordinary_setup_ignores_inherited_reset_with_and_without_bin_setup
    run_ok(@linked, "setup")
    connection(@target) { |db| db.exec("UPDATE resources SET token = 'edited'") }
    [ true, false ].each do |bin_setup|
      File.unlink(File.join(@linked, "bin/setup")) unless bin_setup
      run_ok(@linked, "setup", env: { "RAILTREE_RESET" => "1" })
      assert_equal [ "edited" ], tokens(@target)
    end
  end

  def test_concurrent_worktrees_share_a_single_clean_build
    other = File.join(@directory, "another")
    git(@main, "worktree", "add", "--quiet", "--detach", other)
    write_app(other)
    configure(other)
    results = [ @linked, other ].map { |root| Thread.new { run_app(root, "setup") } }.map(&:value)
    results.each do |output, status|
      assert status.success?, output
      assert_includes output, "Copied #{@template}"
    end
    assert_equal 1, results.count { |out, _| out.include?("Built seeded template") }
    assert_equal [ "seeded" ], tokens(@target)
    assert_equal [ "seeded" ], tokens(database("development", Railtree::GitWorktree.new(other)))
  end

  def test_target_url_cannot_replace_remove_or_copy_an_existing_template
    connection_only = { "DATABASE_URL" => "postgresql:///?username=rw_test&host=#{@socket}" }
    run_ok(@linked, "template", "refresh", env: connection_only)
    original = template_tag(@template)
    create(@source, token: "keep")
    seed("replacement")
    [ [ "template", "refresh" ], [ "template", "remove" ], [ "setup" ], [ "reset" ] ].each do |action|
      output, status = run_app(@linked, *action, env: { "DATABASE_URL" => "postgresql:///#{@source}" })
      refute status.success?, output
      assert_match(/connection details only/, output)
      assert_equal original, template_tag(@template)
      refute_includes names, @target
      assert_equal [ "keep" ], tokens(@source)
    end
  end

  def test_alternating_branches_reuse_each_fingerprint
    outputs = %w[A A B A B].each_with_index.map do |token, index|
      root = branch("branch-#{index}", token)
      output = run_ok(root, "setup")
      assert_equal [ token ], tokens(database("development", Railtree::GitWorktree.new(root)))
      output
    end
    assert_equal [ true, false, true, false, false ], outputs.map { |out| out.include?("Built seeded template") }
    assert_equal [ 4, 5 ], [ @template, "#{@template}_2" ].map { |slot| JSON.parse(template_tag(slot)).fetch("used") }
    refute_includes names, "#{@template}_3"
  end

  def test_configurable_cache_size_and_explicit_seed_file
    configure(@linked, seeded: { "cache_size" => 2, "seed_file" => "db/catalog_seeds.rb" })
    File.write(File.join(@linked, "db/catalog_seeds.rb"), "Resource.create!(token: 'catalog') if Rails.env.development?\n")
    assert_includes run_ok(@linked, "template", "status"), "missing (0/2 cached)"
    run_ok(@linked, "setup")
    assert_equal [ "catalog" ], tokens(@target)
    assert_includes run_ok(@linked, "template", "status"), "current (1/2 cached)"
  end

  def test_smaller_cache_still_discovers_and_removes_higher_slots
    configure(@linked, seeded: { "cache_size" => 2 })
    run_ok(@linked, "template", "refresh")
    seed("second")
    run_ok(@linked, "template", "refresh")
    second = template_oid("#{@template}_2")

    configure(@linked, seeded: { "cache_size" => 1 })
    assert_includes run_ok(@linked, "template", "status"), "current (2 cached, limit 1)"
    seed("third")
    assert_includes run_ok(@linked, "template", "refresh"), "Built seeded template #{@template} "
    assert_equal second, template_oid("#{@template}_2")
    run_ok(@linked, "template", "remove")
    assert_empty template_snapshot
  end

  def test_concurrent_different_fingerprints_remain_reusable
    roots = %w[A B].map { |token| branch("branch-#{token}", token) }
    results = roots.map { |root| Thread.new { run_app(root, "setup") } }.map(&:value)
    results.each do |out, status|
      assert status.success?, out
      assert_includes out, "Built seeded template"
    end
    roots.zip(%w[A B]).each do |root, token|
      assert_includes run_ok(root, "template", "status"), "current (2/3 cached)"
      assert_equal [ token ], tokens(database("development", Railtree::GitWorktree.new(root)))
    end
  end

  def test_lru_eviction_preserves_other_entries_and_checkout_cleanup
    env = { "CALLBACK" => "yes", "SAFE_SEEDS" => "yes" }
    seed("A")
    run_ok(@linked, "template", "refresh")
    seed("B")
    run_ok(@linked, "setup", env:)
    second = "#{@template}_2"
    connection(@target) do |db|
      source = db.exec("SELECT value FROM ar_internal_metadata WHERE key = 'railtree_cloned_from'").getvalue(0, 0)
      assert_equal second, source
    end
    seed("C")
    run_ok(@linked, "template", "refresh")
    before = template_snapshot
    refute_includes run_ok(branch("reuse", "A"), "setup"), "Built seeded template"
    seed("B")
    assert_includes run_ok(@linked, "template", "status"), "current (3/3 cached)"
    assert_equal before.fetch(second), template_snapshot.fetch(second)
    seed("D")
    run_ok(@linked, "template", "refresh")
    after = template_snapshot
    assert_equal before.fetch(@template).first, after.fetch(@template).first
    assert_equal before.fetch("#{@template}_3"), after.fetch("#{@template}_3")
    refute_equal before.fetch(second).first, after.fetch(second).first
    assert_equal [ "B" ], tokens(@target)
    run_ok(@linked, "archive", env:)
    assert_includes File.readlines(@events, chomp: true), "B"
    assert_equal after, template_snapshot
    run_ok(@linked, "template", "remove")
    assert_empty template_snapshot
  end

  def test_failed_build_refresh_and_copy_preserve_full_cache
    %w[A B C].each do |token|
      seed(token)
      run_ok(@linked, "template", "refresh")
    end
    before = template_snapshot
    seed("A")
    out, status = run_app(@linked, "setup", env: { "PREPARE_CLONE" => "reject" })
    refute status.success?, out
    assert_includes out, "prepare_primary_clone failed"
    assert_equal before, template_snapshot
    %w[A D].each do |token|
      seed(token)
      out, status = run_app(@linked, "template", "refresh", env: { "FAIL_SEED" => "yes" })
      refute status.success?, out
      assert_includes out, "seed failed"
      assert_equal before, template_snapshot
    end
    refute_includes names, @target
    refute names.any? { |name| name.start_with?("railtree_stage_", "railtree_previous_") }
  end

  def test_unverified_slot_blocks_setup_refresh_and_reset_but_only_verified_slots_are_removed
    run_ok(@linked, "template", "refresh")
    second = "#{@template}_2"
    create(second, token: "unrelated")
    before = template_snapshot
    [ [ "setup" ], [ "template", "refresh" ] ].each do |action|
      out, status = run_app(@linked, *action)
      refute status.success?, out
      assert_includes out, "Refusing unverified template #{second}"
      assert_equal before, template_snapshot
    end
    run_ok(@linked, "setup", "--strategy=fresh")
    out, status = run_app(@linked, "reset", env: { "CALLBACK" => "yes", "SAFE_SEEDS" => "yes" })
    refute status.success?, out
    assert_includes out, "Refusing unverified template #{second}"
    assert_equal "setup\n", File.read(@events)
    assert_equal [ "seeded" ], tokens(@target)
    out, status = run_app(@linked, "template", "remove")
    refute status.success?, out
    assert_includes out, "Refusing unverified template #{second}"
    assert_equal before.slice(second), template_snapshot
    assert_equal [ "unrelated" ], tokens(second)
  end

  def test_fresh_agent_waits_for_a_one_time_seeded_build_without_pruning
    write_config(@linked, "name" => @app)
    ready = File.join(@directory, "building")
    release = File.join(@directory, "continue")
    File.open(File.join(@linked, "db/seeds.rb"), "a") do |file|
      file.puts <<~RUBY
        if ENV["PAUSE_BUILD"] && Rails.env.development?
          require "timeout"
          File.write(#{ready.inspect}, "")
          Timeout.timeout(30) { sleep 0.02 until File.exist?(#{release.inspect}) }
        end
      RUBY
    end
    waiting = File.join(@directory, "waiting")
    wrapper = File.join(@linked, "bin/worktree")
    File.write(wrapper, <<~RUBY + File.read(wrapper))
      if ARGV.include?("hook")
        File.prepend(Module.new do
          def flock(mode)
            File.write(#{waiting.inspect}, "") if path.end_with?("setup.lock")
            super
          end
        end)
      end
    RUBY
    build = Thread.new { run_app(@linked, "setup", "--strategy=seeded", env: { "PAUSE_BUILD" => "1" }) }
    Timeout.timeout(20) { sleep 0.02 until File.exist?(ready) || !build.alive? }
    assert File.exist?(ready)
    agent = Thread.new { run_app(@linked, "hook") }
    Timeout.timeout(20) { sleep 0.02 until File.exist?(waiting) || !agent.alive? }
    assert File.exist?(waiting)
    refute File.exist?(@events)
    File.write(release, "")
    [ build, agent ].each do |thread|
      output, status = thread.value
      assert status.success?, output
    end
    assert_equal "setup\n", File.read(@events)
    assert_equal [ "seeded" ], tokens(@target)
  ensure
    File.write(release, "") if release
    build&.join
    agent&.join
  end

  def test_schema_changes_and_new_migrations_refresh_the_template
    run_ok(@linked, "setup")
    run_ok(@linked, "archive")
    File.open(File.join(@linked, "db/schema.rb"), "a") do |f|
      f.puts "ActiveRecord::Schema[8.0].define { create_table :widgets }"
    end
    assert_includes run_ok(@linked, "setup"), "Built seeded template"
    assert table?(@target, "widgets")
    run_ok(@linked, "archive")
    File.write(File.join(@linked, "db/migrate/20260101000000_create_parts.rb"), <<~RUBY)
      class CreateParts < ActiveRecord::Migration[8.0]
        def change
          create_table :parts
        end
      end
    RUBY
    assert_includes run_ok(@linked, "setup"), "Built seeded template"
    assert table?(@target, "parts")
  end

  def test_interrupted_or_failed_schema_is_never_published
    file = File.join(@linked, "db/schema.rb")
    schema = File.read(file)
    before = names.sort
    [ "raise Interrupt", "raise 'broken schema'" ].each do |line|
      File.write(file, schema + line + "\n")
      output, status = run_app(@linked, "setup")
      refute status.success?, output
      assert_equal before, names.sort
    end
    File.write(file, schema)
    run_ok(@linked, "setup")
    assert_equal [ "seeded" ], tokens(@target)
  end

  def test_unrecognized_template_is_never_replaced
    create(@template, token: "unrelated")
    output, status = run_app(@linked, "setup")
    refute status.success?, output
    assert_includes output, "Refusing unverified template"
    assert_equal [ "unrelated" ], tokens(@template)
    refute_includes names, @target
  end

  def test_mismatched_slot_identity_or_invalid_counter_cannot_authorize_removal
    run_ok(@linked, "template", "refresh")
    parsed = JSON.parse(template_tag(@template))
    oid = template_oid
    invalids = [
      JSON.generate(parsed.merge("slot" => "#{@template}_2")),
      JSON.generate(parsed.merge("used" => 0)),
      JSON.generate(parsed.merge("oid" => 0)),
      JSON.generate(parsed.merge("server" => "0")),
      JSON.generate(parsed.merge("railtree_template" => 2)),
      "not-json"
    ]
    invalids.each do |invalid|
      set_tag(@template, invalid)
      output, status = run_app(@linked, "template", "remove")
      refute status.success?, output
      assert_includes output, "Refusing unverified template"
      assert_equal oid, template_oid
    end
  end

  def test_seeded_template_reuses_only_seed_rows_and_honors_maintenance
    create(@source, token: "personal")
    assert_includes run_ok(@linked, "setup"), "Built seeded template"
    assert_equal [ "seeded" ], tokens(@target)
    connection(@target) { |db| db.exec("UPDATE resources SET token='edited'") }
    assert_empty run_ok(@linked, "hook")
    run_ok(@linked, "archive")
    refute_includes run_ok(@linked, "setup"), "Built seeded template"
    assert_equal [ "seeded" ], tokens(@target)
    old = template_oid
    run_ok(@linked, "template", "refresh")
    refute_equal old, template_oid
    run_ok(@linked, "template", "remove")
    refute_includes names, @template
    assert_equal [ "seeded" ], tokens(@target)
    assert_equal [ "personal" ], tokens(@source)
  end

  def test_failed_seed_leaves_previous_cache_and_seed_dependency_changes_rebuild
    File.write(File.join(@linked, "colors.txt"), "green")
    configure(@linked, seeded: { "dependencies" => [ "colors.txt" ] })
    run_ok(@linked, "setup")
    run_ok(@linked, "archive")
    old = template_oid
    path = File.join(@linked, "db/seeds.rb")
    File.write(path, "raise 'cannot seed' if Rails.env.development?")
    before = names.sort
    out, status = run_app(@linked, "setup")
    refute status.success?, out
    assert_includes out, "cannot seed"
    assert_equal before, names.sort
    assert_equal old, template_oid
    File.write(path, "Resource.create!(token: File.read('colors.txt')) if Rails.env.development?")
    run_ok(@linked, "setup")
    assert_equal [ "green" ], tokens(@target)
    run_ok(@linked, "archive")
    File.write(File.join(@linked, "colors.txt"), "blue")
    assert_includes run_ok(@linked, "setup"), "Built seeded template"
    assert_equal [ "blue" ], tokens(@target)
  end

  def test_explicit_seed_requires_split_then_provisions_the_copy
    configure(@linked, setup: { "seed" => true })
    out, status = run_app(@linked, "setup")
    refute status.success?, out
    assert_includes out, "db/railtree_seeds.rb"
    File.write(File.join(@linked, "db/railtree_seeds.rb"), "Resource.create!(token: 'common')")
    run_ok(@linked, "setup")
    assert_equal %w[common seeded], tokens(@target).sort
    run_ok(@linked, "reset")
    assert_equal %w[common seeded], tokens(@target).sort
    run_ok(@linked, "archive")
    run_ok(@linked, "setup")
    assert_equal %w[common seeded], tokens(@target).sort
  end

  def test_seeded_clone_refuses_unprepared_cleanup_and_callback_failure
    before = names.sort
    out, status = run_app(@linked, "setup", env: { "CALLBACK" => "yes" })
    refute status.success?, out
    assert_includes out, "prepare_primary_clone"
    assert_equal before, names.sort
    out, status = run_app(@linked, "setup", env: { "CALLBACK" => "yes", "PREPARE_CLONE" => "reject" })
    refute status.success?, out
    refute_includes names, @target
    refute names.any? { |db| db.start_with?("railtree_stage_") }
    env = { "CALLBACK" => "yes", "PREPARE_CLONE" => "yes" }
    run_ok(@linked, "setup", env:)
    run_ok(@linked, "archive", env:)
    assert_includes names, @template
  end

  def test_explicitly_safe_seeds_allow_cleanup_without_a_hook
    env = { "CALLBACK" => "yes", "SAFE_SEEDS" => "yes" }
    run_ok(@linked, "setup", env:)
    assert_equal [ "seeded" ], tokens(@target)
    run_ok(@linked, "reset", env:)
    assert_equal "setup\nseeded\nsetup\n", File.read(@events)
    remove_linked

    out, status = run_app(@main, "prune", env: { "CALLBACK" => "yes", "PREPARE_CLONE" => "yes" })
    refute status.success?, out
    assert_includes out, "Cannot run before_database_drop"
    assert_equal [ "seeded" ], tokens(@target)
    run_ok(@main, "prune", env:)
    assert_equal "setup\nseeded\nsetup\nseeded\n", File.read(@events)
    refute_includes names, @target
    assert_includes names, @template
  end

  def test_safe_seeds_require_the_original_template_source
    env = { "CALLBACK" => "yes", "SAFE_SEEDS" => "yes" }
    run_ok(@linked, "setup", env:)
    connection(@target) do |db|
      db.exec_params("UPDATE ar_internal_metadata SET value = $1 WHERE key = 'railtree_cloned_from'", [ @source ])
    end
    out, status = run_app(@linked, "archive", env:)
    refute status.success?, out
    assert_includes out, "Cannot run before_database_drop"
    assert_equal "setup\n", File.read(@events)
    assert_equal [ "seeded" ], tokens(@target)
  end

  def test_safe_seeds_require_explicit_opt_in_at_copy_time
    env = { "CALLBACK" => "yes", "SAFE_SEEDS" => "yes" }
    out, status = run_app(@linked, "setup", env: env.merge("SAFE_SEEDS" => "true"))
    refute status.success?, out
    assert_includes out, "prepare_primary_clone"
    run_ok(@linked, "setup")
    out, status = run_app(@linked, "archive", env:)
    refute status.success?, out
    assert_includes out, "Cannot run before_database_drop"
    assert_equal [ "seeded" ], tokens(@target)
  end

  def test_safe_seeds_do_not_authorize_main_clones
    env = { "CALLBACK" => "yes", "SAFE_SEEDS" => "yes" }
    create(@source, token: "shared")
    out, status = run_app(@linked, "setup", "--strategy=clone", env:)
    refute status.success?, out
    assert_includes out, "prepare_primary_clone"
    refute_includes names, @target
    run_ok(@linked, "setup", "--strategy=clone", env: { "SAFE_SEEDS" => "yes" })
    out, status = run_app(@linked, "archive", env:)
    refute status.success?, out
    assert_includes out, "Cannot run before_database_drop"
    assert_equal [ "shared" ], tokens(@target)
    assert_equal [ "shared" ], tokens(@source)
  end

  def test_safe_seeds_do_not_bypass_a_configured_preparation_hook
    env = { "CALLBACK" => "yes", "SAFE_SEEDS" => "yes", "PREPARE_CLONE" => "reject" }
    out, status = run_app(@linked, "setup", env:)
    refute status.success?, out
    assert_includes out, "prepare_primary_clone failed"
    refute_includes names, @target
    run_ok(@linked, "setup", env: env.merge("PREPARE_CLONE" => "yes"))
    assert_equal [ "detached" ], tokens(@target)
    out, status = run_app(@linked, "archive", env: env.except("PREPARE_CLONE"))
    refute status.success?, out
    assert_includes out, "Cannot run before_database_drop"
  end

  def test_status_refresh_expiry_and_dependency_directories
    inputs = File.join(@linked, "palette")
    FileUtils.mkdir_p(File.join(inputs, "nested"))
    configure(@linked, seeded: { "dependencies" => [ "palette" ], "max_age" => "7d" })
    assert_includes run_ok(@linked, "template", "status"), "missing (0/3 cached)"
    refute_includes names, @template
    run_ok(@linked, "template", "refresh")
    assert_includes run_ok(@linked, "template", "status"), "current"
    old = template_oid
    File.write(File.join(inputs, "nested/colors.csv"), "blue")
    assert_includes run_ok(@linked, "template", "status"), "stale (1/3 cached)"
    assert_equal old, template_oid
    run_ok(@linked, "template", "refresh")
    assert_equal old, template_oid
    second = "#{@template}_2"
    previous = template_oid(second)
    run_ok(@linked, "template", "refresh")
    assert_equal old, template_oid
    refute_equal previous, template_oid(second)
    previous = template_oid(second)
    created = Time.now.to_i - 3600
    parsed = JSON.parse(template_tag(second))
    set_tag(second, JSON.generate(parsed.merge("created" => created)))
    refute_includes run_ok(@linked, "setup"), "Built seeded template"
    assert_equal created, JSON.parse(template_tag(second)).fetch("created")
    run_ok(@linked, "archive")
    set_tag(second, JSON.generate(parsed.merge("created" => 1)))
    assert_includes run_ok(@linked, "template", "status"), "expired"
    refute_includes names, @target
    assert_includes run_ok(@linked, "setup"), "Built seeded template"
    refute_equal previous, template_oid(second)
    assert_equal old, template_oid
    assert_includes run_ok(@linked, "template", "status"), "current"
  end

  def test_override_only_fills_missing_databases_and_reset_rebuilds_from_selected_data
    create(@source, token: "local")
    run_ok(@linked, "setup", "--strategy=clone")
    assert_equal [ "local" ], tokens(@target)
    run_ok(@linked, "setup")
    assert_equal [ "local" ], tokens(@target)
    refute_includes names, @template
    run_ok(@linked, "reset")
    assert_equal [ "seeded" ], tokens(@target)
    oid = template_oid
    run_ok(@linked, "reset", "--strategy=fresh")
    assert_equal [ "seeded" ], tokens(@target)
    assert_equal oid, template_oid
    assert_equal [ "local" ], tokens(@source)
  end

  def test_fresh_reset_after_one_time_copy_honors_cleanup_then_clears_clone_protection
    write_config(@linked, "name" => @app, "database" => { "prune" => true, "strategy" => "fresh" })
    env = { "CALLBACK" => "yes", "PREPARE_CLONE" => "yes" }
    run_ok(@linked, "setup", "--strategy=seeded", env:)
    out, status = run_app(@linked, "reset", env: env.merge("CALLBACK" => "fail"))
    refute status.success?, out
    assert_includes out, "callback failed"
    assert_equal [ "detached" ], tokens(@target)

    run_ok(@linked, "reset", env:)
    assert_equal [ "seeded" ], tokens(@target)
    run_ok(@linked, "archive", env: { "CALLBACK" => "yes" })
    refute_includes names, @target
    assert_includes names, @template
  end

  def test_invalid_reset_preserves_all_databases_and_never_invokes_cleanup
    run_ok(@linked, "setup", "--strategy=fresh")
    create(@source, "production", token: "private")
    env = { "CALLBACK" => "yes", "PREPARE_CLONE" => "yes" }
    snapshot = -> { @admin.exec("SELECT datname, oid FROM pg_database ORDER BY datname").values }
    before = snapshot.call
    [
      [ { "name" => @app, "setup" => { "seed" => true }, "database" => { "prune" => true, "strategy" => "seeded" } }, env, "db/railtree_seeds.rb" ],
      [ { "name" => @app, "database" => { "prune" => true, "strategy" => "seeded", "seeded" => { "dependencies" => [ "missing" ] } } }, env, "Missing template dependency" ],
      [ { "name" => @app, "database" => { "prune" => true, "strategy" => "seeded" } }, env.except("PREPARE_CLONE"), "prepare_primary_clone" ],
      [ { "name" => @app, "database" => { "prune" => true, "strategy" => "clone", "clone" => { "roles" => [ "unknown" ] } } }, env, "Cannot clone unknown" ],
      [ { "name" => @app, "database" => { "prune" => true, "strategy" => "clone" } }, env.except("PREPARE_CLONE"), "prepare_primary_clone" ],
      [ { "name" => @app, "database" => { "prune" => true, "strategy" => "clone" } }, env, "environment metadata" ]
    ].each do |settings, variables, error|
      write_config(@linked, settings)
      output, status = run_app(@linked, "reset", env: variables)
      refute status.success?, output
      assert_includes output, error
      assert_equal before, snapshot.call
      assert_equal "setup\n", File.read(@events)
      assert File.exist?(@store.setup_marker_path)
    end
    assert_equal [ "seeded" ], tokens(@target)
  end

  def test_archive_releases_clone_protection_before_fresh_setup
    write_config(@linked, "name" => @app, "database" => { "prune" => true, "strategy" => "fresh" })
    env = { "CALLBACK" => "yes", "PREPARE_CLONE" => "yes" }
    run_ok(@linked, "setup", "--strategy=seeded", env:)
    state_path = @store.checkout_state_path(@tree)
    registration = -> { JSON.parse(File.read(@store.registry_path)).dig("worktrees", @linked) }
    original = registration.call
    out, status = run_app(@linked, "archive", env: env.merge("CALLBACK" => "fail"))
    refute status.success?, out
    assert_equal original, registration.call
    assert_equal true, JSON.parse(File.read(state_path)).fetch("primary_clone")
    run_ok(@linked, "archive", env:)
    assert_equal false, JSON.parse(File.read(state_path)).fetch("primary_clone")
    assert_equal original.merge("primary_clone" => false), registration.call
    run_ok(@linked, "archive", env:)
    run_ok(@linked, "setup", env:)
    run_ok(@linked, "archive", env:)
    refute_includes names, @target
    assert_equal "setup\ndetached\ndetached\nsetup\nseeded\n", File.read(@events)
  end

  def test_copy_setup_without_pruning_tracks_only_new_empty_writers_for_reset
    write_config(@linked, "name" => @app, "database" => { "strategy" => "seeded" })
    File.unlink(File.join(@linked, "db/queue_schema.rb"))
    queue = database("development_queue")
    run_ok(@linked, "setup")
    run_ok(@linked, "reset")
    assert table?(queue, "ar_internal_metadata")
    entry = JSON.parse(File.read(@store.registry_path)).dig("worktrees", @linked)
    assert_equal false, entry["managed"]
    refute entry.key?("server")
    @admin.exec("DROP DATABASE #{@admin.quote_ident(queue)}")
    create(queue, nil)
    run_ok(@linked, "setup")
    refute table?(queue, "ar_internal_metadata")
    out, status = run_app(@linked, "reset")
    refute status.success?, out
    assert_includes out, "environment metadata"
    assert_equal [ "seeded" ], tokens(@target)
  end

  def test_creation_settings_are_used_for_builds_and_invalidate_the_template
    path = File.join(@linked, "config/database.yml")
    original = File.read(path)
    create(@source, token: "personal")
    File.write(path, original.sub("primary:", "primary:\n    template: #{@source}"))
    output, status = run_app(@linked, "template", "refresh")
    refute status.success?, output
    assert_includes output, "designated PostgreSQL template"
    refute_includes names, @template
    options = "primary:\n    template: template0\n    encoding: LATIN1\n    locale_provider: libc\n    locale: C"
    File.write(path, original.sub("primary:", options))
    run_ok(@linked, "setup")
    [ @template, @target ].each do |name|
      result = @admin.exec_params("SELECT pg_encoding_to_char(encoding) FROM pg_database WHERE datname = $1", [ name ])
      assert_equal "LATIN1", result.getvalue(0, 0)
    end
    %w[template locale_provider locale].each do |key|
      File.write(path, original.sub("primary:", options.sub(/\n    #{key}: .+/, "")))
      assert_includes run_ok(@linked, "template", "status"), "stale"
    end
  end

  def test_reset_without_pruning_checks_cleanup_and_does_not_enroll_the_checkout
    write_config(@linked, "name" => @app, "database" => { "prune" => false, "strategy" => "seeded" })
    env = { "CALLBACK" => "yes", "PREPARE_CLONE" => "yes" }
    run_ok(@linked, "setup", env:)
    connection(@target) { |db| db.exec("UPDATE resources SET token = 'edited'") }
    out, status = run_app(@linked, "reset", env: env.merge("CALLBACK" => "fail"))
    refute status.success?, out
    assert_includes out, "callback failed"
    assert_equal [ "edited" ], tokens(@target)
    run_ok(@linked, "reset", env:)
    assert_equal [ "detached" ], tokens(@target)
    entry = JSON.parse(File.read(@store.registry_path)).dig("worktrees", @linked)
    assert_equal false, entry["managed"]
    refute entry.key?("server")
  end

  def test_missing_configured_dependency_fails_closed
    configure(@linked, seeded: { "dependencies" => [ "missing.csv" ] })
    output, status = run_app(@linked, "setup")
    refute status.success?, output
    assert_includes output, "Missing template dependency"
    refute_includes names, @template
    refute_includes names, @target
  end

  def test_failed_refresh_keeps_the_old_template_and_checkout
    run_ok(@linked, "setup")
    old = template_oid
    File.write(File.join(@linked, "db/seeds.rb"), "raise Interrupt")
    before = names.sort
    output, status = run_app(@linked, "template", "refresh")
    refute status.success?, output
    assert_equal before, names.sort
    assert_equal old, template_oid
    assert_equal [ "seeded" ], tokens(@target)
  end

  def test_template_does_not_participate_in_pruning_or_cleanup_retries
    env = { "CALLBACK" => "yes", "PREPARE_CLONE" => "yes" }
    run_ok(@linked, "setup", env:)
    remove_linked
    before = names.sort
    output, status = run_app(@main, "prune", env: env.merge("CALLBACK" => "fail"))
    refute status.success?, output
    assert_includes output, "callback failed"
    assert_equal before, names.sort
    run_ok(@main, "prune", env:)
    assert_includes names, @template
    refute_includes names, @target
  end

  def test_application_owned_primary_and_files_are_published_only_after_restore
    directory = File.join(@store.templates_dir, "#{@template}-*")
    output, status = run_with_artifacts(@linked, failure: "primary")
    refute status.success?, output
    assert_includes output, "expected isolated destination"
    output, status = run_with_artifacts(@linked, expected: @source)
    refute status.success?, output
    assert_includes output, "isolated PostgreSQL"
    output, status = run_with_artifacts(@linked, failure: "capture")
    refute status.success?, output
    assert_includes output, "capture failed"
    assert_empty Dir[directory]
    refute_includes names, @template
    output, status = run_with_artifacts(@linked, failure: "restore")
    refute status.success?, output
    assert_includes output, "restore failed"
    refute_includes names, @target
    assert_equal 1, Dir[directory].size
    oid = template_oid
    output, status = run_with_artifacts(@linked)
    assert status.success?, output
    refute_includes output, "Built seeded template"
    assert_equal 1, JSON.parse(template_tag(@template)).fetch("railtree_template")
    assert_equal oid, template_oid
    assert_equal [ "seeded" ], tokens(@target)
    assert_equal "seeded", File.read(File.join(@linked, "title"))
    run_ok(@linked, "template", "remove")
    assert_empty Dir[directory]
  end

  def test_artifacts_follow_generations_through_reuse_failure_and_eviction
    files = -> { Dir[File.join(@store.templates_dir, "#{@template}*/title")].to_h { |path| [ path, File.read(path) ] } }
    %w[A B C A].each_with_index do |token, index|
      root = branch("files-#{index}", token)
      output, status = run_with_artifacts(root)
      assert status.success?, output
      assert_equal token, File.read(File.join(root, "title"))
      refute_includes output, "Built seeded template" if index == 3
    end
    before = files.call
    assert_equal %w[A B C], before.values.sort
    snapshot = template_snapshot
    root = branch("files-D", "D")
    output, status = run_with_artifacts(root, failure: "capture")
    refute status.success?, output
    assert_includes output, "capture failed"
    assert_equal before, files.call
    assert_equal snapshot, template_snapshot
    output, status = run_with_artifacts(root)
    assert status.success?, output
    assert_equal "D", File.read(File.join(root, "title"))
    assert_equal %w[A C D], files.call.values.sort
    assert_equal before.except(before.key("B")), files.call.slice(*before.keys)
    run_ok(@linked, "template", "remove")
    assert_empty Dir[File.join(@store.templates_dir, "#{@template}*/*")]
  end

  def test_bad_template_settings_are_rejected
    [
      { "database" => { "strategy" => "seeded", "seeded" => { "dependencies" => [ "../outside" ] } } },
      { "database" => { "strategy" => "seeded", "seeded" => { "dependencies" => [ "/tmp" ] } } },
      { "database" => { "strategy" => "seeded", "seeded" => { "dependencies" => "lib" } } },
      { "database" => { "strategy" => "seeded", "seeded" => { "max_age" => "0d" } } },
      { "database" => { "strategy" => "seeded", "seeded" => { "max_age" => "never" } } },
      { "database" => { "strategy" => "schema" } },
      { "database" => { "strategy" => "seeded", "external" => [ "primary" ] } },
      { "setup" => { "command" => [ "bin/custom" ] }, "database" => { "strategy" => "seeded" } }
    ].each do |settings|
      assert_raises(Railtree::Error) do
        Railtree::Config.new({ "name" => @app }.merge(settings))
      end
    end
  end

  private
    def run_with_artifacts(root, failure: nil, expected: database("development", Railtree::GitWorktree.new(root)))
      script = <<~'RUBY'
        require "railtree/seeded_template"
        class Covers
          def capture(connection, directory)
            File.write(File.join(directory, "title"), connection.select_value("SELECT token FROM resources"))
            ENV["FAIL"] != "capture"
          end

          def restore(connection, directory)
            title = File.read(File.join(directory, "title"))
            File.write("title", title)
            ENV["FAIL"] != "restore"
          end
        end
        original = ActiveRecord::Base.connection_db_config
        begin
          Railtree::SeededTemplate.prepare!(primary: (original unless ENV["FAIL"] == "primary"), destination: ENV.fetch("EXPECTED"),
            name: ENV.fetch("APP_NAME"), artifacts: Covers.new)
        ensure
          raise "Wrong connection" unless original == ActiveRecord::Base.connection_db_config
        end
      RUBY
      env = { "APP_NAME" => @app, "EXPECTED" => expected, "FAIL" => failure }
      run_app(root, "runner", script, env:, script: "bin/rails")
    end

    def seed(token, root = @linked)
      File.write(File.join(root, "db/seeds.rb"), <<~RUBY)
        raise "seed failed" if ENV["FAIL_SEED"]
        Resource.create!(token: #{token.inspect}) if Rails.env.development?
      RUBY
    end

    def branch(name, token)
      root = File.join(@directory, name)
      git(@main, "worktree", "add", "--quiet", "-b", name, root)
      write_app(root)
      configure(root)
      seed(token, root)
      root
    end

    def template_snapshot
      result = @admin.exec_params(<<~SQL, [ @template, "#{@template}_2", "#{@template}_3" ])
        SELECT datname, oid, shobj_description(oid, 'pg_database') FROM pg_database WHERE datname IN ($1, $2, $3)
      SQL
      result.values.to_h { |name, oid, tag| [ name, [ oid, tag ] ] }
    end

    def template_oid(name = @template)
      template_snapshot.fetch(name).first
    end

    def template_tag(name)
      template_snapshot.fetch(name).last
    end

    def set_tag(name, tag)
      @admin.exec("COMMENT ON DATABASE #{@admin.quote_ident(name)} IS #{@admin.escape_literal(tag)}")
    end

    def configure(root, setup: nil, seeded: nil)
      db = { "prune" => true, "strategy" => "seeded" }
      db["seeded"] = seeded if seeded
      settings = { "name" => @app, "database" => db }
      settings["setup"] = setup if setup
      write_config(root, settings)
      File.write(File.join(root, "db/schema.rb"), <<~RUBY)
        ActiveRecord::Schema[8.0].define do
          create_table :resources do |t|
            t.string :token
          end
        end
      RUBY
      File.write(File.join(root, "db/seeds.rb"), "Resource.create!(token: 'seeded') if Rails.env.development?\n") unless File.exist?(File.join(root, "db/seeds.rb"))
    end

    def table?(name, table)
      connection(name) { |db| db.exec_params("SELECT to_regclass($1)", [ table ]).getvalue(0, 0) }
    end

    def tokens(name)
      connection(name) { |db| db.exec("SELECT token FROM resources").column_values(0) }
    end
end
