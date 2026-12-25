require "test_helper"

class StateStoreTest < Minitest::Test
  include RepositoryFixture

  def setup
    super
    @tree = Railtree::GitWorktree.new(@linked)
    @config = Railtree::Config.new("name" => "shop")
    @store = Railtree::StateStore.new(@tree, @config)
  end

  def test_namespaces_all_files_inside_railtree_directories
    assert_equal File.join(@tree.common_dir, "railtree/shop/registry.json"), @store.registry_path
    assert_equal File.join(@tree.common_dir, "railtree/shop/registry.lock"), @store.registry_lock_path
    assert_equal File.join(@tree.common_dir, "railtree/shop/templates/cache.lock"), @store.template_lock_path
    assert_equal File.join(@tree.git_dir, "railtree/shop/checkout.json"), @store.checkout_state_path
    assert_equal File.join(@tree.git_dir, "railtree/shop/setup"), @store.setup_marker_path
    assert_equal File.join(@tree.git_dir, "railtree/shop/setup.lock"), @store.setup_lock_path
    assert_equal File.join(@tree.git_dir, "railtree/configured/#{Digest::SHA256.hexdigest("")}"),
      Railtree::StateStore.configuration_marker(@tree)
  end

  def test_atomic_json_roundtrip_and_symlink_rejection
    @store.write_json(@store.registry_path, { "version" => 1, "worktrees" => {} })
    assert_equal({ "version" => 1, "worktrees" => {} }, @store.read_json(@store.registry_path, invalid_message: "bad"))

    File.unlink(@store.registry_path)
    File.symlink("/etc/hosts", @store.registry_path)
    assert_raises(Railtree::Error) { @store.read_json(@store.registry_path, invalid_message: "bad") }
    assert_raises(Railtree::Error) { @store.write_json(@store.registry_path, {}) }
    assert_raises(Railtree::Error) { @store.touch(@store.registry_path) }
  end
end
