require "test_helper"

class GitWorktreeTest < Minitest::Test
  include RepositoryFixture
  GitWorktree = Railtree::GitWorktree

  def test_main_checkout_and_git_free_copy_use_normal_defaults
    refute GitWorktree.new(@main).linked?
    refute GitWorktree.new(@directory).linked?
    assert_equal "app", GitWorktree.new(@main).service_name("app")
    assert_equal "app", GitWorktree.new(@directory).service_name("app")
  end

  def test_linked_worktree_detection_does_not_spawn_git
    [ @main, @linked, @directory ].each do |path|
      worktree = GitWorktree.new(path)
      def worktree.git_output(*)
        raise "unexpected git subprocess"
      end

      assert_equal path == @linked, worktree.linked?
      assert_equal File.join(@main, ".git"), worktree.common_dir unless path == @directory
    end
  end

  def test_relative_gitdir_and_commondir_resolve_in_pure_ruby
    custom = File.join(@directory, "relative-wt")
    git_storage = File.join(@main, ".git/worktrees/relative-wt")
    FileUtils.mkdir_p([ custom, git_storage ])
    File.write(File.join(git_storage, "commondir"), "../..\n")
    File.write(File.join(custom, ".git"), "gitdir: ../main/.git/worktrees/relative-wt\n")

    worktree = GitWorktree.new(custom)
    assert worktree.linked?
    assert_equal File.realpath(git_storage), worktree.git_dir
    assert_equal File.realpath(File.join(@main, ".git")), worktree.common_dir
  end

  def test_missing_or_invalid_commondir_cannot_make_a_linked_checkout_standalone
    path = GitWorktree.new(@linked).git_path("commondir")
    File.unlink(path)
    assert_raises(Railtree::Error) { GitWorktree.new(@linked).linked? }
    [ "", ".", "missing", @directory ].each do |value|
      File.write(path, value)
      assert_raises(Railtree::Error) { GitWorktree.new(@linked).linked? }
    end
  end

  def test_submodule_dot_git_file_without_commondir_is_not_a_linked_worktree
    sub = File.join(@directory, "submodule")
    mod_dir = File.join(@main, ".git/modules/submodule")
    FileUtils.mkdir_p(File.dirname(mod_dir))
    git(@main, "init", "--quiet", "--separate-git-dir", mod_dir, sub)

    worktree = GitWorktree.new(sub)
    refute worktree.linked?
    assert_equal File.realpath(mod_dir), worktree.git_dir
    assert_equal File.realpath(mod_dir), worktree.common_dir
  end

  def test_linked_worktrees_have_bounded_identities_independent_of_their_branch
    worktree = GitWorktree.new(@linked)
    assert worktree.linked?
    assert_match(/\A[a-z0-9_]{1,8}_[a-f0-9]{8}\z/, worktree.identity)
    name = worktree.service_name("app")
    assert_equal "#{worktree.identity.tr("_", "-")}.app", name

    git(@linked, "switch", "--quiet", "-c", "another-branch")
    assert_equal worktree.identity, GitWorktree.new(@linked).identity
    git(@linked, "switch", "--quiet", "--detach")
    assert_equal name, GitWorktree.new(@linked).service_name("app")
  end

  def test_identical_directory_names_differ_and_symlinks_keep_the_same_identity
    other = File.join(@directory, "other", File.basename(@linked))
    git(@main, "worktree", "add", "--quiet", "--detach", other)
    refute_equal GitWorktree.new(@linked).identity, GitWorktree.new(other).identity

    alias_path = File.join(@directory, "alias")
    File.symlink(@linked, alias_path)
    assert_equal GitWorktree.new(@linked).identity, GitWorktree.new(alias_path).identity
  end

  def test_long_and_unusual_checkout_names_produce_valid_database_identifiers
    path = File.join(@directory, "雪 !\n" + "long-name" * 15)
    git(@main, "worktree", "add", "--quiet", "--detach", path)
    worktree = GitWorktree.new(path)

    assert_match(/\A[a-z0-9_]{1,8}_[a-f0-9]{8}\z/, worktree.identity)
    assert_operator "bookmarket_#{worktree.identity}_development_123456".bytesize, :<, 63
    assert_match(/\A[a-z0-9-]+\.app\z/, worktree.service_name("app"))
  end

  def test_truncated_identities_have_no_leading_or_trailing_separators
    %w[worktree-db-child abcdefg-feature].each do |name|
      path = File.join(@directory, name)
      FileUtils.mkdir_p(path)

      assert_match(/\A[a-z0-9]+(?:[-_.][a-z0-9]+)*\z/, "app-demo-#{GitWorktree.new(path).identity}")
    end
  end

  def test_links_a_missing_file_from_the_main_checkout_and_can_be_repeated
    [ @main, @linked ].each { |path| FileUtils.mkdir_p(File.join(path, "config")) }
    File.write(File.join(@main, "config/master.key"), "main-key")
    worktree = GitWorktree.new(@linked)

    assert worktree.link_file("config/master.key")
    assert File.symlink?(File.join(@linked, "config/master.key"))
    assert_equal "main-key", File.read(File.join(@linked, "config/master.key"))
    refute worktree.link_file("config/master.key")
  end

  def test_preserves_a_local_file_and_a_broken_symlink
    [ @main, @linked ].each { |path| FileUtils.mkdir_p(File.join(path, "config")) }
    File.write(File.join(@main, "config/master.key"), "main-key")
    destination = File.join(@linked, "config/master.key")
    File.write(destination, "local-key")
    worktree = GitWorktree.new(@linked)

    refute worktree.link_file("config/master.key")
    assert_equal "local-key", File.read(destination)
    File.unlink(destination)
    File.symlink("missing-key", destination)
    refute worktree.link_file("config/master.key")
    assert_equal "missing-key", File.readlink(destination)
  end

  def test_linking_cannot_escape_or_share_mutable_state
    worktree = GitWorktree.new(@linked)
    File.symlink(@main, File.join(@linked, "config"))
    %w[../file /file .git/info tmp/cache storage/data log/test db/app.sqlite3 config/master.key].each do |path|
      assert_raises(Railtree::Error) { worktree.link_file(path) }
    end
  end

  def test_a_missing_source_does_not_create_a_link
    refute GitWorktree.new(@linked).link_file("config/master.key")
    refute File.symlink?(File.join(@linked, "config/master.key"))
  end

  def test_worktrees_of_a_bare_repository_do_not_assume_a_main_checkout
    bare = File.join(@directory, "bare.git")
    git(@directory, "clone", "--quiet", "--bare", @main, bare)
    path = File.join(@directory, "bare-source-checkout")
    git(bare, "worktree", "add", "--quiet", "--detach", path)
    worktree = GitWorktree.new(path)

    assert worktree.linked?
    refute worktree.link_file("config/master.key")
  end

  def test_service_names_replace_underscores_for_hostnames
    config = Railtree::Config.new(@main, "name" => "book_market")
    assert_equal "book-market", config.service_name(GitWorktree.new(@main))
    assert_equal "book_market_development", config.database("development")
  end

  def test_nested_rails_app_uses_checkout_identity_and_links_the_corresponding_main_app
    main = File.join(@main, "apps/shop")
    linked = File.join(@linked, "apps/shop")
    FileUtils.mkdir_p([ File.join(main, "config"), linked ])
    File.write(File.join(main, "config/master.key"), "shop key")
    tree = GitWorktree.new(linked)
    assert tree.linked?
    assert_equal @linked, tree.root
    assert_equal linked, tree.app_root
    assert_equal GitWorktree.new(@linked).identity, tree.identity
    assert tree.link_file("config/master.key")
    assert_equal "shop key", File.read(File.join(linked, "config/master.key"))
    refute File.exist?(File.join(@linked, "config/master.key"))
  end

  def test_git_path_is_specific_to_each_worktree
    refute_equal GitWorktree.new(@main).git_path("marker"), GitWorktree.new(@linked).git_path("marker")
    assert File.absolute_path?(GitWorktree.new(@linked).git_path("marker"))
  end
end
