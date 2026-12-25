require "test_helper"
require "rails"
require "active_record/railtie"
require "generators/railtree/install_generator"

class InstallGeneratorTest < Minitest::Test
  def setup
    @root = File.join(Dir.mktmpdir("generator-test"), "my-app")
    FileUtils.mkdir_p(File.join(@root, ".claude"))
    File.write(File.join(@root, ".gitignore"), "/log/*\n")
    File.write(File.join(@root, ".claude/settings.json"), JSON.generate("permissions" => { "deny" => [ "x" ] }))
  end

  def teardown
    FileUtils.remove_entry(File.dirname(@root))
  end

  def test_default_install_preserves_custom_files_and_skips_integrations
    FileUtils.mkdir_p(file("bin"))
    File.write(file("bin/dev"), "foreman start")
    before = Dir.glob(file("**/*"), File::FNM_DOTMATCH).select { |path| File.file?(path) }
    generate
    after = Dir.glob(file("**/*"), File::FNM_DOTMATCH).select { |path| File.file?(path) }
    assert_equal [ file("bin/worktree"), file("config/railtree.yml") ], (after - before).sort
    assert_equal "foreman start", File.read(file("bin/dev"))
    assert_equal "/log/*\n", File.read(file(".gitignore"))
    refute_includes File.read(file(".claude/settings.json")), "hooks"
    settings = YAML.safe_load_file(file("config/railtree.yml"))
    assert_equal "worktree", settings.dig("server", "hostname")
    assert_equal Railtree::Config::ISOLATION_DEFAULTS, settings.fetch("isolation")
    refute settings.key?("database")
    File.write(file("bin/worktree"), "custom setup")
    File.write(file("config/railtree.yml"), "name: saved")
    generate("--force")
    assert_equal "custom setup", File.read(file("bin/worktree"))
    assert_equal "name: saved", File.read(file("config/railtree.yml"))
  end

  def test_seeded_installs_without_enabling_pruning_or_an_extra_seed_pass
    generate("--database-strategy=seeded")
    settings = YAML.safe_load_file(file("config/railtree.yml"))
    assert_equal "seeded", settings.dig("database", "strategy")
    refute settings.dig("database", "prune")
    refute settings.dig("setup", "seed")
  end

  def test_clone_opts_into_primary_without_pruning
    generate("--database-strategy=clone")
    settings = YAML.safe_load_file(file("config/railtree.yml"))
    assert_equal "clone", settings.dig("database", "strategy")
    assert_includes File.read(file("config/railtree.yml")), "copy_uploads: false"
    refute settings.dig("database", "prune")
  end

  def test_clone_hint_uses_the_managed_local_primary_without_connecting
    original = ActiveRecord::Base.configurations
    primary = { "adapter" => "postgresql", "database" => "my_app_development", "host" => "/missing/socket" }
    ActiveRecord::Base.configurations = { "development" => primary }
    assert_includes generate.first, "PostgreSQL detected"
    [ { "host" => "remote.invalid" }, { "database" => "custom" }, { "replica" => true },
      { "database_tasks" => false } ].each do |override|
      ActiveRecord::Base.configurations = { "development" => primary.merge(override) }
      refute_includes generate.first, "PostgreSQL detected"
    end
    ActiveRecord::Base.configurations = { "development" => primary, "production" => primary }
    refute_includes generate.first, "PostgreSQL detected"
  ensure
    ActiveRecord::Base.configurations = original
  end

  def test_clone_hint_respects_existing_railtree_settings
    original = ActiveRecord::Base.configurations
    ActiveRecord::Base.configurations = {
      "development" => { "adapter" => "postgresql", "database" => "my_app_development", "host" => "localhost" }
    }
    FileUtils.mkdir_p(file("config"))
    [ "database: false", "setup:\n  command: [bin/custom]", "database:\n  strategy: seeded" ].each do |setting|
      saved = "name: my_app\n#{setting}\n"
      File.write(file("config/railtree.yml"), saved)
      refute_includes generate.first, "PostgreSQL detected"
      assert_equal saved, File.read(file("config/railtree.yml"))
    end
  ensure
    ActiveRecord::Base.configurations = original
  end

  def test_writes_setup_for_orca_claude_and_codex
    generate("--orca", "--claude", "--codex", "--portless")

    settings = YAML.safe_load_file(file("config/railtree.yml"))
    assert_equal "my_app", settings.fetch("name")
    assert File.executable?(file("bin/worktree"))
    refute File.exist?(file("bin/dev"))
    assert_equal true, settings.dig("server", "portless")
    assert_includes File.read(file("bin/worktree")), 'require "railtree/cli"'
    assert_includes File.read(file("bin/worktree")), "Railtree::CLI.start"
    assert_includes File.read(file("orca.yaml")), "bin/worktree setup"
    refute_includes File.read(file("orca.yaml")), "archive"
    refute settings.dig("database", "prune")
    assert_includes File.read(file(".codex/environments/environment.toml")), "bin/worktree setup"
    assert_includes File.read(file(".worktreeinclude")), "config/master.key"
    assert_includes File.read(file(".gitignore")), "/.claude/worktrees/"

    claude = JSON.parse(File.read(file(".claude/settings.json")))
    assert_equal [ "x" ], claude.dig("permissions", "deny")
    hook = claude.dig("hooks", "SessionStart", 0)
    assert_equal "startup", hook.fetch("matcher")
    assert_includes hook.dig("hooks", 0, "command"), '"hook"'
  end

  def test_prune_enables_setup_and_archive_without_changing_the_wrapper
    generate("--prune", "--orca")
    assert_equal true, YAML.safe_load_file(file("config/railtree.yml")).dig("database", "prune")
    orca = YAML.safe_load_file(file("orca.yaml"))
    assert_equal "wait-for-setup", orca["setupAgentStartupPolicy"]
    assert_equal "#!/usr/bin/env bash\nbin/worktree setup\n", orca.dig("scripts", "setup")
    assert_equal "#!/usr/bin/env bash\nbin/worktree archive\n", orca.dig("scripts", "archive")
    refute_includes File.read(file("bin/worktree")), "archive"
    refute File.exist?(file("bin/setup"))
  end

  def test_rerunning_does_not_duplicate_hooks_or_gitignore_entries
    generate("--claude")
    generate("--claude")

    settings = JSON.parse(File.read(file(".claude/settings.json")))
    assert_equal 1, settings.dig("hooks", "SessionStart").size
    assert_equal 1, File.read(file(".gitignore")).scan("/.claude/worktrees/").size
  end

  def test_rejects_invalid_worktree_hostnames_before_writing_files
    [ "shop_", "a" * 64 ].each do |name|
      error = assert_raises(SystemExit) { generate("--app-name", name, "--codex") }
      refute error.success?
      assert_includes error.message, "--app-name"
      refute File.exist?(file("config/railtree.yml"))
      refute File.exist?(file("bin/worktree"))
      refute File.exist?(file(".codex/environments/environment.toml"))
    end
    generate("--app-name", "a" * 63)
    assert_equal "a" * 63, Railtree::Config.load(@root).name
  end

  def test_app_name_option
    generate("--app-name", "kur", "--codex")

    assert_equal "kur", YAML.safe_load_file(file("config/railtree.yml")).fetch("name")
    assert_includes File.read(file(".codex/environments/environment.toml")), 'name = "kur"'
  end

  def test_default_app_name_strips_leading_and_trailing_underscores
    trailing = File.join(File.dirname(@root), "-my-app-")
    FileUtils.mkdir_p(trailing)
    capture_io { Railtree::Generators::InstallGenerator.start([], destination_root: trailing) }
    assert_equal "my_app", Railtree::Config.load(trailing).name
  end

  def test_claude_hook_runs_the_session_worktree_setup
    generate("--claude")
    command = JSON.parse(File.read(file(".claude/settings.json"))).dig("hooks", "SessionStart", 0, "hooks", 0, "command")
    system("git", "init", "--quiet", @root, exception: true)
    File.write(file("bin/worktree"), "#!/bin/sh\necho \"ran $1 in $(pwd)\"\n")
    FileUtils.mkdir_p(file("app"))

    output = IO.popen([ "sh", "-c", command ], "r+", chdir: Dir.tmpdir) do |io|
      io.write(JSON.generate("cwd" => file("app")))
      io.close_write
      io.read
    end

    assert_includes output, "ran hook"
  end

  private
    def generate(*arguments)
      capture_io { Railtree::Generators::InstallGenerator.start(arguments, destination_root: @root) }
    end

    def file(path)
      File.join(@root, path)
    end
end
