require "test_helper"
require "stringio"
require "railtree/cli"

class CLITest < Minitest::Test
  include RepositoryFixture

  def setup
    super
    FileUtils.mkdir_p(File.join(@linked, "config"))
    File.write(File.join(@linked, "config/railtree.yml"), {
      "name" => "shop",
      "database" => { "strategy" => "seeded", "prune" => true }
    }.to_yaml)
  end

  def test_help_and_version
    out = StringIO.new
    assert_equal 0, Railtree::CLI.new(@linked, stdout: out).run([ "--help" ])
    assert_includes out.string, "Usage: bin/worktree"
    assert_includes out.string, "server [-- args...]"
    assert_includes out.string, "template status|refresh|remove"
    refute_includes out.string, "hook [claude]"

    out = StringIO.new
    assert_equal 0, Railtree::CLI.new(@linked, stdout: out).run([ "--version" ])
    assert_equal "#{Railtree::VERSION}\n", out.string
  end

  def test_info_outputs_text_and_json
    out = StringIO.new
    assert_equal 0, Railtree::CLI.new(@linked, stdout: out).run([ "info" ])
    assert_includes out.string, "App: shop"
    assert_includes out.string, "Linked: true"
    assert_includes out.string, "Database strategy: seeded"
    assert_includes out.string, "Estimated database names (conventional server names only)"
    refute_includes out.string, "Development database:"

    json_out = StringIO.new
    assert_equal 0, Railtree::CLI.new(@linked, stdout: json_out).run([ "info", "--json" ])
    data = JSON.parse(json_out.string)
    assert_equal "shop", data["app"]
    assert_equal true, data["linked"]
    assert_equal Railtree::GitWorktree.new(@linked).identity, data["identity"]
    assert_equal "seeded", data.dig("database", "strategy")
    refute data["database"].key?("development")
    refute data["database"].key?("test")
    %w[development test].each do |env|
      assert_equal "shop_#{data["identity"]}_#{env}", data.dig("database", "conventional_estimates", env)
    end
  end

  def test_doctor_hides_application_output_returns_status_and_never_marks_the_checkout
    FileUtils.mkdir_p(File.join(@linked, "bin"))
    script = File.join(@linked, "bin/rails")
    File.write(script, "#!#{RbConfig.ruby}\nputs 'private-marker'\nwarn 'private-marker'\nexit 1\n")
    File.chmod(0o755, script)

    out = StringIO.new
    assert_equal 1, Railtree::CLI.new(@linked, stdout: out).run([ "doctor", "--json" ])
    refute_includes out.string, "private-marker"
    assert_equal 1, JSON.parse(out.string).fetch("errors")
    refute File.exist?(Railtree::GitWorktree.new(@linked).git_path("railtree"))

    File.write(script, "#!#{RbConfig.ruby}\nputs 'RAILTREE_CHECKS=[]'\n")
    out = StringIO.new
    assert_equal 0, Railtree::CLI.new(@linked, stdout: out).run([ "doctor" ])
    assert_includes out.string, "WARN"
    assert_equal 1, Railtree::CLI.new(@linked, stdout: StringIO.new).run([ "doctor", "--strict" ])

    File.write(File.join(@linked, "config/railtree.yml"), "name: shop\nserver:\n  services: [vite]\n  port_range: [11111, 11111]\n")
    out = StringIO.new
    assert_equal 1, Railtree::CLI.new(@linked, stdout: out).run([ "doctor", "--json" ])
    assert_equal 1, JSON.parse(out.string).fetch("errors")
  end

  def test_unknown_abbreviated_and_extra_arguments_exit_nonzero
    [ [ "--unknown" ], [ "--skip-server" ], [ "bogus" ], [ "server", "--reset" ],
      [ "server", "--binding", "--", "localhost" ], [ "server", "extra" ],
      [ "archive", "--dry-run" ], [ "template", "forget" ], [ "template", "status", "extra" ],
      [ "setup", "--strategy=clone", "--strategy=fresh" ], [ "hook", "claude" ],
      [ "reset", "--s=clone" ], [ "prune", "--d" ], [ "info", "--j" ],
      [ "exec", "--r=primary", "console" ], [ "--help", "extra" ], [ "--version", "extra" ] ].each do |args|
      output, status = run_cli(@linked, *args)
      refute status.success?, "Expected failure for #{args.inspect}, got: #{output}"
    end
  end

  def test_doctor_exits_nonzero_for_errors_and_strict_warnings
    FileUtils.mkdir_p(File.join(@linked, "bin"))
    script = File.join(@linked, "bin/rails")
    File.write(script, "#!#{RbConfig.ruby}\nputs 'RAILTREE_CHECKS=[]'\n")
    File.chmod(0o755, script)

    output, status = run_cli(@linked, "doctor", env: { "RAILS_ENV" => "production" })
    assert_equal 1, status.exitstatus, output
    assert_includes output, "Run doctor in development or test"
    output, status = run_cli(@linked, "doctor", "--strict")
    assert_equal 1, status.exitstatus, output
    assert_includes output, "0 errors"
    output, status = run_cli(@linked, "doctor")
    assert status.success?, output
  end

  private
    def run_cli(path, *args, env: {})
      script = <<~RUBY
        $LOAD_PATH.unshift #{LIB.inspect}
        require "railtree/cli"
        Railtree::CLI.start(#{path.inspect}, ARGV)
      RUBY
      output = IO.popen([ env, RbConfig.ruby, "-e", script, "--", *args ], err: [ :child, :out ], &:read)
      [ output, $? ]
    end
end
