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
    Railtree::CLI.new(@linked, stdout: out).run([ "--help" ])
    assert_includes out.string, "Usage: bin/worktree"
    assert_includes out.string, "template status|refresh|remove"

    out = StringIO.new
    Railtree::CLI.new(@linked, stdout: out).run([ "--version" ])
    assert_equal "#{Railtree::VERSION}\n", out.string
  end

  def test_info_outputs_text_and_json
    out = StringIO.new
    Railtree::CLI.new(@linked, stdout: out).run([ "info" ])
    assert_includes out.string, "App: shop"
    assert_includes out.string, "Linked: true"
    assert_includes out.string, "Database strategy: seeded"
    assert_includes out.string, "Estimated database names (conventional server names only)"
    refute_includes out.string, "Development database:"

    json_out = StringIO.new
    Railtree::CLI.new(@linked, stdout: json_out).run([ "info", "--json" ])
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

  def test_unknown_commands_and_flags_exit_nonzero
    [ [ "--unknown" ], [ "--skip-server" ], [ "bogus" ], [ "server", "--reset" ],
      [ "archive", "--dry-run" ], [ "template", "forget" ], [ "template", "status", "extra" ],
      [ "setup", "--strategy=clone", "--strategy=fresh" ], [ "hook", "unknown" ] ].each do |args|
      output, status = run_cli(@linked, *args)
      refute status.success?, "Expected failure for #{args.inspect}, got: #{output}"
    end
  end

  private
    def run_cli(path, *args)
      script = <<~RUBY
        $LOAD_PATH.unshift #{LIB.inspect}
        require "railtree/cli"
        Railtree::CLI.new(#{path.inspect}).run(ARGV)
      RUBY
      output = IO.popen([ RbConfig.ruby, "-e", script, *args ], err: [ :child, :out ], &:read)
      [ output, $? ]
    end
end
