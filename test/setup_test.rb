require "test_helper"
require "socket"
require "stringio"
require "railtree/setup"

class SetupTest < Minitest::Test
  include RepositoryFixture

  def test_only_boolean_true_marks_managed_on_setup_and_no_orphans_need_no_extra_rails_boot
    registry = File.join(@main, ".git/railtree/app/registry.json")
    [ {}, { "database" => { "prune" => false } }, { "database" => { "prune" => true } } ].each do |settings|
      prepare(@linked, settings)
      output, status = run_script(@linked, "worktree", "setup")
      assert status.success?, output
      prune = settings.dig("database", "prune") == true
      assert File.exist?(registry)
      assert_equal prune, JSON.parse(File.read(registry)).dig("worktrees", @linked, "managed")
      assert_equal [ "rails db:prepare" ], calls(@linked).grep(/\Arails /)
      File.delete(File.join(@linked, "calls"))
    end
    assert_equal [ @linked ], JSON.parse(File.read(registry)).fetch("worktrees").keys
  end

  def test_cloning_only_runs_for_normal_linked_development_setup
    [ @main, @linked ].each do |dir|
      prepare(dir, "database" => { "strategy" => "clone" }, "server" => { "portless" => false })
      output, status = run_script(dir, "worktree", "setup")
      assert status.success?, output
      expected = dir == @linked ? [ "rails railtree:pre_setup", "setup --skip-server", "rails db:prepare" ] : [ "setup --skip-server" ]
      assert_equal expected, calls(dir)
    end
    File.delete(File.join(@linked, "calls"))
    output, status = run_script(@linked, "worktree", "setup", variables: { "RAILS_ENV" => "test" })
    assert status.success?, output
    assert_equal [ "setup --skip-server" ], calls(@linked)
  end

  def test_reset_requires_the_exact_flag_before_running_any_command
    prepare(@linked, "server" => { "portless" => false })
    [ [ "-r" ], [ "up", "--r" ], [ "setup", "--res" ], [ "setup", "--reset", "--res" ] ].each do |args|
      output, status = run_script(@linked, "worktree", *args)
      refute status.success?, output
      assert_includes output, "invalid option"
      assert_empty calls(@linked)
    end
    output, status = run_script(@linked, "worktree", "setup", "--reset")
    assert status.success?, output
    assert_includes calls(@linked), "setup --skip-server --reset"
  end

  def test_strategy_and_maintenance_guards
    prepare(@linked, "database" => { "strategy" => "seeded" })
    prepare(@main, "database" => { "strategy" => "seeded" })
    [ [ @main, "template", "refresh" ], [ @main, "setup", "--strategy=clone" ],
      [ @linked, "setup", "--strategy=missing" ], [ @linked, "template", "forget" ],
      [ @linked, "template", "remove", "--reset" ],
      [ @linked, "setup", "--strategy=clone", "--strategy=fresh" ] ].each do |dir, *args|
      output, status = run_script(dir, "worktree", *args)
      refute status.success?, output
      refute File.exist?(File.join(dir, "calls"))
    end
  end

  def test_incompatible_cloning_settings_are_rejected
    [
      { "name" => "app", "database" => { "strategy" => "clone", "external" => [ "primary" ] } },
      { "name" => "app", "setup" => { "command" => [ "bin/custom" ] }, "database" => { "strategy" => "clone" } },
      { "name" => "app", "database" => { "strategy" => "clone", "clone" => { "roles" => true } } },
      { "name" => "app", "database" => { "strategy" => "clone", "clone" => { "roles" => [ "" ] } } },
      { "name" => "app", "database" => { "strategy" => "clone", "clone" => { "on_busy" => "never" } } },
      { "name" => "app", "database" => { "strategy" => "clone", "clone" => { "on_busy" => false } } },
      { "name" => "app", "database" => { "strategy" => "clone", "clone" => { "on_busy" => nil } } },
      { "name" => "app", "database" => { "strategy" => "fresh", "clone" => { "on_busy" => "dump" } } },
      { "name" => "app", "database" => { "strategy" => "seeded", "clone" => { "on_busy" => "dump" } } }
    ].each do |settings|
      assert_raises(Railtree::Error) { Railtree::Config.new(settings) }
    end

    prepare(@linked, "database" => { "strategy" => "clone", "clone" => { "on_busy" => "dump" } })
    assert_equal "dump", Railtree::Config.load(@linked).database.clone.on_busy
    %w[fresh seeded].each do |strategy|
      overridden = Railtree::Config.load(@linked, strategy:)
      assert_equal strategy, overridden.database.strategy
      assert_nil overridden.database.clone
    end
  end

  def test_existing_dev_script_gets_a_stable_port_or_explicit_override
    prepare(@linked, "server" => { "portless" => false })
    script(@linked, "dev", 'puts ENV.fetch("PORT")')
    output, status = run_script(@linked, "worktree", "setup", variables: { "PORT" => nil })
    assert status.success?, output
    port = output[%r{http://#{Regexp.escape(service_name(@linked))}\.localhost:(\d+)}, 1]
    assert_includes 10_000...30_000, port.to_i
    assert_empty calls(@linked).grep(/portless/)
    assert_equal port, run_script(@linked, "worktree", "server", variables: { "PORT" => nil }).first.strip
    override = TCPServer.open("127.0.0.1", 0) { |server| server.local_address.ip_port.to_s }
    assert_equal override, run_script(@linked, "worktree", "server", variables: { "PORT" => override }).first.strip
    output, status = run_script(@linked, "worktree", "server", "--", "--binding", "localhost", variables: { "PORT" => override })
    assert status.success?, output
    assert_equal override, output.strip
  end

  def test_reports_a_port_conflict
    prepare(@linked, "server" => { "portless" => false })
    TCPServer.open("127.0.0.1", 0) do |server|
      port = server.local_address.ip_port.to_s
      output, status = run_script(@linked, "worktree", "server", variables: { "PORT" => port })
      refute status.success?
      assert_includes output, "Port #{port} is unavailable"
    end
  end

  def test_custom_commands_own_setup_and_server_arguments
    prepare(@linked,
      "setup" => { "command" => [ "bin/setup", "custom" ] },
      "server" => { "command" => [ "bin/hello", "two words" ], "portless" => false })
    script(@linked, "hello", "p ARGV")
    output, status = run_script(@linked, "worktree")
    assert status.success?, output
    assert_equal [ "setup custom" ], calls(@linked)
    assert_includes output, '["two words"]'
  end

  def test_disabling_database_isolation_never_forwards_reset_or_runs_implicit_database_setup
    prepare(@linked, "database" => false, "server" => { "portless" => false })
    output, status = run_script(@linked, "worktree", "reset")
    refute status.success?, output
    assert_includes output, "database: false"
    assert_empty calls(@linked)
    store = Railtree::StateStore.new(Railtree::GitWorktree.new(@linked), Railtree::Config.load(@linked))
    refute File.exist?(store.setup_marker_path)

    output, status = run_script(@linked, "worktree", "setup")
    assert status.success?, output
    assert_empty calls(@linked)

    prepare(@linked, "database" => false, "server" => { "portless" => false }, "setup" => { "command" => [ "bin/setup", "custom" ] })
    output, status = run_script(@linked, "worktree", "setup")
    assert status.success?, output
    assert_equal [ "setup custom" ], calls(@linked)
  end

  def test_missing_setup_and_dev_use_single_boot_railtree_setup_and_rails_server
    prepare(@linked, "server" => { "portless" => false })
    File.unlink(File.join(@linked, "bin/setup"))
    File.unlink(File.join(@linked, "bin/dev"))
    output, status = run_script(@linked, "worktree")
    assert status.success?, output
    assert_equal [ "rails railtree:setup", "rails db:prepare", "rails server" ], calls(@linked)
  end

  def test_cleanup_refuses_main_archive_non_development_and_extra_arguments
    prepare(@main)
    prepare(@linked)
    [ [ @main, [ "archive" ], {} ], [ @linked, [ "prune", "--reset" ], {} ],
      [ @linked, [ "archive" ], { "RAILS_ENV" => "production" } ],
      [ @linked, [ "prune" ], { "RAILS_ENV" => "test" } ] ].each do |path, args, variables|
      output, status = run_script(path, "worktree", *args, variables:)
      refute status.success?, output
      refute File.exist?(File.join(path, "calls"))
    end
  end

  def test_prints_main_and_linked_urls_without_starting_a_server
    [ @main, @linked ].each do |path|
      prepare(path)

      output, status = run_script(path, "worktree", "setup")

      assert status.success?, output
      name = service_name(path)
      assert_includes output, "App URL: https://#{name}.localhost"
      calls = calls(path)
      assert_equal [ "portless get #{name} --no-worktree" ], calls.grep(/\Aportless /)
      assert_includes calls, "setup --skip-server"
      refute_includes calls, "rails db:seed"
      assert_equal path == @linked, calls.include?("rails db:prepare")
    end
  end

  def test_portless_service_name_is_shared_by_setup_info_and_server
    identity = Railtree::GitWorktree.new(@linked).identity
    [ @main, @linked ].each do |path|
      server = { "portless" => true, "service_name" => " HTTPS://API.123app.localhost/orders ", "command" => %w[bin/rails server] }
      prepare(path, "name" => "app123", "server" => server)
      name = path == @main ? "api.123app" : "#{identity.tr("_", "-")}.api.123app"
      url = "https://#{name}.localhost"

      output, status = run_script(path, "worktree", "setup")
      assert status.success?, output
      assert_includes output, "App URL: #{url}"
      assert_includes calls(path), "portless get #{name} --no-worktree"

      output, status = run_script(path, "worktree", "info", "--json")
      assert status.success?, output
      info = JSON.parse(output)
      assert_equal "app123", info.fetch("app")
      assert_equal name, info.fetch("service_name")
      assert_equal url, info.fetch("url")
      database = path == @main ? "app123_development" : "app123_#{identity}_development"
      assert_equal database, info.dig("database", "conventional_estimates", "development")

      output, status = run_script(path, "worktree", "server", "--", "--pid", "tmp/server pid")
      assert status.success?, output
      assert_equal [ "--name", name, "bin/rails", "server", "--pid", "tmp/server pid" ], JSON.parse(File.read(File.join(path, "calls.argv")))
    end
  end

  def test_overlong_portless_label_is_rejected_before_setup_info_or_server_runs
    prepare(@linked, "server" => { "portless" => true, "service_name" => "api.#{"a" * 64}.shop" })
    %w[setup info server].each do |command|
      output, status = run_script(@linked, "worktree", command)
      refute status.success?, output
      assert_includes output, "server.service_name"
      assert_includes output, "63 characters"
    end
    assert_empty calls(@linked)
  end

  def test_portless_service_name_can_match_a_subcommand
    prepare(@main, "server" => { "portless" => true, "service_name" => "run" })
    output, status = run_script(@main, "worktree", "server")
    assert status.success?, output
    assert_equal [ "portless --name run bin/dev" ], calls(@main)
  end

  def test_linked_output_names_isolated_databases_and_notes
    prepare(@linked, "database" => { "prune" => true }, "setup" => { "notes" => [ "Start jobs: bin/jobs" ] })

    output, status = run_script(@linked, "worktree", "setup")

    assert status.success?, output
    identity = Railtree::GitWorktree.new(@linked).identity
    assert_includes output, "Development database: app_#{identity}_development"
    assert_includes output, "Test database: app_#{identity}_test"
    assert_includes output, "Start jobs: bin/jobs"
  end

  def test_seeds_when_configured_except_on_reset
    prepare(@linked, "setup" => { "seed" => true })

    output, status = run_script(@linked, "worktree", "setup")
    assert status.success?, output
    assert_includes calls(@linked), "rails db:seed"

    File.delete(File.join(@linked, "calls"))
    output, status = run_script(@linked, "worktree", "reset")
    assert status.success?, output
    assert_equal [ "portless get #{service_name(@linked)} --no-worktree", "setup --skip-server --reset", "rails db:reset" ], calls(@linked)
  end

  def test_links_the_main_checkout_key_unless_the_environment_provides_one
    prepare(@linked)
    FileUtils.mkdir_p(File.join(@main, "config"))
    File.write(File.join(@main, "config/master.key"), "main-key")

    output, status = run_script(@linked, "worktree", "setup")
    assert status.success?, output
    refute File.symlink?(File.join(@linked, "config/master.key"))

    output, status = run_script(@linked, "worktree", "setup", variables: { "RAILS_MASTER_KEY" => nil })
    assert status.success?, output
    assert File.symlink?(File.join(@linked, "config/master.key"))
  end

  def test_a_required_missing_key_fails_before_running_setup
    prepare(@linked, "setup" => { "require_master_key" => true })

    output, status = run_script(@linked, "worktree", "setup", variables: { "RAILS_MASTER_KEY" => nil })

    refute status.success?
    assert_includes output, "Missing credentials key"
    assert_includes output, "RAILS_MASTER_KEY"
    refute File.exist?(File.join(@linked, "calls"))
  end

  def test_failed_rails_setup_stops_before_seeding_test_preparation_and_server
    prepare(@linked, "setup" => { "seed" => true })
    File.write(File.join(@linked, "bin/setup"), "#!#{RbConfig.ruby}\nwarn 'Setup failed --skip-server'; exit 23\n")

    output, status = run_script(@linked, "worktree")

    refute status.success?
    assert_includes output, "Setup failed"
    assert_includes output, "bin/setup --skip-server failed"
    assert_empty calls(@linked).grep(/\A(rails|portless [^g])/)
  end

  def test_starts_the_proxied_server_after_database_preparation
    prepare(@linked)

    output, status = run_script(@linked, "worktree")

    assert status.success?, output
    assert_includes calls(@linked), "rails db:prepare"
    assert_equal "portless #{service_name(@linked)} bin/dev", calls(@linked).last
  end

  def test_server_command_runs_from_the_checkout_and_forwards_configured_arguments
    prepare(@linked, "server" => { "portless" => true, "command" => %w[bin/rails server --pid tmp/server.pid] })

    output, status = run_script(@linked, "worktree", "server")

    assert status.success?, output
    assert_equal [ "portless #{service_name(@linked)} bin/rails server --pid tmp/server.pid" ], calls(@linked)
    assert_equal @linked, File.read(File.join(@linked, "calls.cwd"))
  end

  def test_server_forwards_arguments_to_dev_and_the_rails_fallback
    prepare(@linked, "server" => { "portless" => false })
    script(@linked, "dev", "puts ARGV")
    script(@linked, "rails", "puts ARGV; exit 23")
    arguments = [ "-P", "tmp/server pid", "--tag", "two words", "--tag", "$HOME/*", "--reset", "--", "" ]

    output, status = run_script(@linked, "worktree", "server", "--")
    assert status.success?, output
    assert_empty output

    output, status = run_script(@linked, "worktree", "server", "--", *arguments)
    assert status.success?, output
    assert_equal arguments, output.lines(chomp: true)

    File.unlink(File.join(@linked, "bin/dev"))
    output, status = run_script(@linked, "worktree", "server", "--", *arguments)
    assert_equal 23, status.exitstatus, output
    assert_equal [ "server", *arguments ], output.lines(chomp: true)
    assert_empty calls(@linked)
  end

  def test_rails_fallback_rejects_environment_and_port_flags_before_claiming_the_checkout
    prepare(@linked, "server" => { "portless" => false })
    File.unlink(File.join(@linked, "bin/dev"))
    variables = { "RAILS_ENV" => nil, "RACK_ENV" => nil }

    [ %w[--environment production], %w[-e test], %w[-de production] ].each do |arguments|
      output, status = run_script(@linked, "worktree", "server", "--", *arguments, variables:)
      refute status.success?, arguments.inspect
      assert_includes output, "development"
    end
    [ %w[--port 4100], %w[-p 4100], %w[-p4100], %w[-dp 4100], %w[--skip_port=4100] ].each do |arguments|
      output, status = run_script(@linked, "worktree", "server", "--", *arguments, variables:)
      refute status.success?, arguments.inspect
      assert_includes output, "PORT=4100 bin/worktree server"
    end
    assert_empty calls(@linked)
    refute File.exist?(File.join(@main, ".git/railtree/app/registry.json"))
  end

  def test_server_rejects_overrides_before_launching_dev_or_a_configured_command_with_portless
    overrides = {
      "--environment=production" => "development", "-e=test" => "development",
      "--port=4100" => "Portless", "-p=4100" => "Portless"
    }
    [ {}, { "command" => %w[bin/rails server] } ].each do |settings|
      prepare(@linked, "server" => settings.merge("portless" => true))
      overrides.each do |flag, message|
        output, status = run_script(@linked, "worktree", "server", "--", "--binding", "localhost", flag)
        refute status.success?, flag
        assert_includes output, message
      end
      assert_empty calls(@linked)
    end
  end

  def test_dev_wrapper_appends_arguments_to_the_configured_command_through_portless_once
    command = %w[bin/rails server --binding 127.0.0.1]
    prepare(@linked, "server" => { "portless" => true, "command" => command })
    wrapper = File.join(@linked, "bin/dev")
    File.write(wrapper, <<~'SH')
      #!/bin/sh
      exec "$(dirname "$0")/worktree" server -- "$@"
    SH
    arguments = [ "--pid", "tmp/server pid", "--tag=a", "--tag=$HOME/*" ]
    output = IO.popen([ environment(@linked, {}), wrapper, *arguments ], chdir: @directory, err: [ :child, :out ], &:read)

    assert $?.success?, output
    assert_equal 1, calls(@linked).size
    assert_equal [ service_name(@linked), *command, *arguments ], JSON.parse(File.read(File.join(@linked, "calls.argv")))
  end

  def test_agent_hook_skips_the_main_checkout
    prepare(@main)

    output, status = run_script(@main, "worktree", "hook")

    assert status.success?, output
    assert_empty output
    refute File.exist?(File.join(@main, "calls"))
  end

  def test_agent_hook_sets_up_a_linked_worktree_once_with_a_summary_on_stdout
    prepare(@linked)

    stdout, stderr, status = run_script_split(@linked, "worktree", "hook")

    assert status.success?, stderr
    assert_includes stdout, "App URL: https://#{service_name(@linked)}.localhost"
    assert_includes stderr, "setup output"
    refute_includes stdout, "setup output"
    assert_includes calls(@linked), "rails db:prepare"
    refute calls(@linked).any? { |call| call.end_with?("rails server") }

    File.delete(File.join(@linked, "calls"))
    stdout, _stderr, status = run_script_split(@linked, "worktree", "hook")
    assert status.success?
    assert_empty stdout
    refute File.exist?(File.join(@linked, "calls"))
  end

  def test_agent_hook_tracks_each_app_in_the_same_worktree
    nested = File.join(@linked, "admin")
    prepare(@linked)
    prepare(nested, "name" => "admin")

    [ @linked, nested ].each do |app|
      output, status = run_script(app, "worktree", "hook")
      assert status.success?, output
      assert_includes calls(app), "setup --skip-server"
    end
    tree = Railtree::GitWorktree.new(@linked)
    assert File.file?(Railtree::StateStore.new(tree, "app").setup_marker_path)
    assert File.file?(Railtree::StateStore.new(tree, "admin").setup_marker_path)

    [ @linked, nested ].each do |app|
      output, status = run_script(app, "worktree", "hook")
      assert status.success?, output
      assert_empty output
      assert_equal 1, calls(app).count("setup --skip-server")
    end
  end

  def test_a_manual_setup_satisfies_the_agent_hook
    prepare(@linked)
    output, status = run_script(@linked, "worktree", "setup")
    assert status.success?, output
    File.delete(File.join(@linked, "calls"))

    output, status = run_script(@linked, "worktree", "hook")

    assert status.success?, output
    refute File.exist?(File.join(@linked, "calls"))
  end

  def test_unique_hostnames_and_secondary_ports
    settings = { "server" => { "services" => %w[vite api-docs] } }
    [ @main, @linked ].each { |root| prepare(root, settings) }
    assert_equal "localhost", URI(Railtree::Workspace.new(@main).info.fetch("url")).host
    info = Railtree::Workspace.new(@linked).info
    assert_equal "#{service_name(@linked)}.localhost", URI(info.fetch("url")).host
    assert_equal %w[vite api-docs], info.fetch("services").keys
    script(@linked, "dev", 'puts ENV.fetch("API_DOCS_PORT")')
    free = TCPServer.open("127.0.0.1", 0) { |s| s.local_address.ip_port.to_s }
    output, status = run_script(@linked, "worktree", "server", variables: { "API_DOCS_PORT" => free })
    assert status.success?, output
    assert_equal free, output.strip
    output, status = run_script(@linked, "worktree", "server", variables: { "VITE_PORT" => free, "PORT" => free })
    refute status.success?
    assert_includes output, "both use port"
    TCPServer.open("127.0.0.1", 0) do |server|
      output, status = run_script(@linked, "worktree", "server", variables: { "VITE_PORT" => server.local_address.ip_port.to_s })
      refute status.success?
      assert_includes output, "VITE_PORT"
    end
  end

  def test_rejects_unsafe_environments_before_any_application_command
    prepare(@linked)
    prepare(@main)
    %w[production staging].each do |env|
      %w[setup up server reset].each do |command|
        _, status = run_script(@linked, "worktree", command, variables: { "RAILS_ENV" => env })
        refute status.success?
      end
    end
    refute run_script(@main, "worktree", "setup", "--reset").last.success?
    refute run_script(@linked, "worktree", "up", "--reset", variables: { "RAILS_ENV" => "test" }).last.success?
    assert_empty calls(@linked)
    assert_empty calls(@main)
  end

  def test_non_pruning_replacement_needs_explicit_adoption
    prepare(@linked)
    assert run_script(@linked, "worktree", "setup").last.success?
    git(@main, "worktree", "remove", "--force", @linked)
    git(@main, "worktree", "add", "--quiet", "--detach", @linked)
    prepare(@linked)
    %w[setup server reset hook].each do |command|
      output, status = run_script(@linked, "worktree", command)
      refute status.success?, output
      assert_includes output, "Previous checkout"
    end
    assert_empty calls(@linked)
    refute run_script(@linked, "worktree", "adopt", "wrong").last.success?
    assert run_script(@linked, "worktree", "adopt", Railtree::GitWorktree.new(@linked).identity).last.success?
    assert run_script(@linked, "worktree", "setup").last.success?
  end

  def test_setup_does_not_clobber_global_stdout
    prepare(@linked, "database" => false, "server" => { "portless" => false })
    captured = StringIO.new
    previous = $stdout
    $stdout = captured
    begin
      out = StringIO.new
      err = StringIO.new
      Railtree::Workspace.new(@linked, environment: { "RAILS_ENV" => "development", "RAILS_MASTER_KEY" => "key" }, stdout: out, stderr: err)
        .setup(agent_hook: true)
      assert_same captured, $stdout
      assert_includes out.string, "App URL:"
    ensure
      $stdout = previous
    end
  end

  private
    def prepare(path, settings = {})
      %w[bin config].each { |directory| FileUtils.mkdir_p(File.join(path, directory)) }
      defaults = { "name" => "app", "server" => { "portless" => true } }
      File.write(File.join(path, "config/railtree.yml"), defaults.merge(settings).to_yaml)
      script(path, "worktree", <<~RUBY)
        $LOAD_PATH.unshift #{LIB.inspect}
        require "railtree/cli"
        Railtree::CLI.start(File.expand_path("..", __dir__), ARGV)
      RUBY
      %w[setup rails dev].each do |command|
        script(path, command, <<~RUBY)
          # Accept --skip-server just like a generated Rails bin/setup.
          puts "setup output"
          File.open(ENV.fetch("STARTUP_CALLS"), "a") { |file| file.puts([File.basename($PROGRAM_NAME), *ARGV].join(" ")) }
        RUBY
      end
      FileUtils.mkdir_p(File.join(@directory, "commands"))
      executable = File.join(@directory, "commands/portless")
      File.write(executable, <<~RUBY)
        #!#{RbConfig.ruby}
        require "json"
        File.open(ENV.fetch("STARTUP_CALLS"), "a") { |file| file.puts(["portless", *ARGV].join(" ")) }
        File.write(ENV.fetch("STARTUP_CALLS") + ".argv", JSON.generate(ARGV))
        File.write(ENV.fetch("STARTUP_CALLS") + ".cwd", Dir.pwd)
        puts "https://\#{ARGV.fetch(1)}.localhost" if ARGV.first == "get"
      RUBY
      FileUtils.chmod(0o755, executable)
    end

    def script(path, name, source)
      file = File.join(path, "bin", name)
      File.write(file, "#!#{RbConfig.ruby}\n#{source}")
      FileUtils.chmod(0o755, file)
    end

    def environment(path, variables)
      { "RAILS_ENV" => "development", "RAILS_MASTER_KEY" => "provided-key", "PORTLESS_URL" => nil,
        "PATH" => "#{@directory}/commands:#{ENV.fetch("PATH")}", "STARTUP_CALLS" => File.join(path, "calls") }.merge(variables)
    end

    def run_script(path, command, *arguments, variables: {})
      output = IO.popen([ environment(path, variables), RbConfig.ruby, File.join(path, "bin", command), *arguments ],
        chdir: @directory, err: [ :child, :out ], &:read)
      [ output, $? ]
    end

    def run_script_split(path, command, *arguments)
      error = File.join(@directory, "stderr")
      stdout = IO.popen([ environment(path, {}), RbConfig.ruby, File.join(path, "bin", command), *arguments ],
        chdir: @directory, err: error, &:read)
      [ stdout, File.read(error), $? ]
    end

    def calls(path)
      File.exist?(File.join(path, "calls")) ? File.readlines(File.join(path, "calls"), chomp: true) : []
    end

    def service_name(path)
      Railtree::GitWorktree.new(path).service_name("app")
    end
end
