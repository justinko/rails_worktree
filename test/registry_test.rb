require "test_helper"
require "railtree/setup"
require "railtree/registry"

class RegistryTest < Minitest::Test
  include RepositoryFixture

  def setup
    super
    @tree = Railtree::GitWorktree.new(@linked)
    @main_tree = Railtree::GitWorktree.new(@main)
    @config = Railtree::Config.new(@main, "name" => "bookmarket")
    @store = Railtree::StateStore.new(@tree, @config)
    @file = @store.registry_path
    @registry = Railtree::Registry.new(@main_tree, @config)
    @linked_registry = Railtree::Registry.new(@tree, @config)
  end

  def test_registers_existing_checkouts_without_changing_previous_registrations
    other = "#{@linked} 2"
    git(@main, "worktree", "add", "--detach", other)
    entry = { "instance" => SecureRandom.uuid, "identity" => @tree.identity, "primary_clone" => false }
    @store.write_json(@store.checkout_state_path(@tree), {
      "version" => Railtree::Registry::SCHEMA_VERSION,
      "instance" => entry["instance"],
      "primary_clone" => false
    })
    @store.write_json(@file, { "version" => Railtree::Registry::SCHEMA_VERSION, "worktrees" => { @linked => entry } })

    assert_empty @registry.run("prune")
    assert File.exist?(@store.registry_lock_path)
    assert_equal entry, entries.fetch(@linked)
    assert_equal [ @linked, other ], entries.keys.sort
    other_state = JSON.parse(File.read(@store.checkout_state_path(Railtree::GitWorktree.new(other))))
    assert_equal other_state.fetch("instance"), entries[other]["instance"]
    before = entries
    git(@linked, "switch", "-c", "feature")
    @linked_registry.run("prepare") { flunk }
    assert_equal before, entries
  end

  def test_archive_preserves_server_and_roles_until_prune_confirms_removal
    @linked_registry.run("prepare")
    @linked_registry.record_setup("123456", %w[queue cable])
    original = entries.fetch(@linked)

    2.times do
      @linked_registry.run("archive") { |entry| assert_equal original, entry }
      @registry.run("prune") { flunk }
      assert_equal original, entries.fetch(@linked)
    end

    git(@main, "worktree", "remove", @linked)
    @registry.run("prune") { |entry| assert_equal original, entry }
    assert_empty entries
  end

  def test_prune_dry_run_verifies_orphans_without_mutating_registry
    @linked_registry.run("prepare")
    @linked_registry.record_setup("123456", %w[queue])
    git(@main, "worktree", "remove", @linked)
    other = File.join(@directory, "new")
    git(@main, "worktree", "add", "--detach", other)
    before = entries

    seen = []
    @registry.run("prune", dry_run: true) do |entry, verify|
      verify.call
      seen << entry.fetch("identity")
    end
    assert_equal [ @tree.identity ], seen
    assert_equal before, entries
    refute File.exist?(@store.checkout_state_path(Railtree::GitWorktree.new(other)))
  end

  def test_protecting_an_unregistered_clone_does_not_authorize_pruning
    @linked_registry.protect_primary_clone("123456")
    refute File.exist?(@file)
    state = JSON.parse(File.read(@store.checkout_state_path(@tree)))
    assert_match Railtree::Registry::UUID, state.fetch("instance")
    assert_equal true, state.fetch("primary_clone")

    @registry.run("prune")
    assert_equal state.fetch("instance"), entries.fetch(@linked).fetch("instance")
    assert_equal true, entries.fetch(@linked).fetch("primary_clone")
    refute entries.fetch(@linked).key?("server")
  end

  def test_clone_protection_recovers_between_registry_and_checkout_state_writes
    @linked_registry.run("prepare")
    @linked_registry.record_setup("123456", [ "queue" ])
    state_path = @store.checkout_state_path(@tree)
    uuid = JSON.parse(File.read(state_path)).fetch("instance")
    assert_raises(Railtree::Error) { @linked_registry.protect_primary_clone("987654") }
    assert_equal false, JSON.parse(File.read(state_path)).fetch("primary_clone")

    @linked_registry.protect_primary_clone("123456")
    # Simulate crash after registry write but before checkout.json write.
    @store.write_json(state_path, { "version" => Railtree::Registry::SCHEMA_VERSION, "instance" => uuid, "primary_clone" => false })
    assert_empty @linked_registry.run("prepare")
    @linked_registry.protect_primary_clone("123456")
    @linked_registry.record_setup("123456", [ "cable" ])

    entry = entries.fetch(@linked)
    assert_equal uuid, entry.fetch("instance")
    assert_equal true, entry.fetch("primary_clone")
    assert_equal true, JSON.parse(File.read(state_path)).fetch("primary_clone")
    assert_equal %w[queue cable], entry.fetch("databases")
  end

  def test_requires_both_git_and_filesystem_removal
    @registry.run("prune")
    File.rename(@linked, "#{@linked}-away")
    _, warning = capture_io { @registry.run("prune") { flunk } }
    assert_includes warning, "Keeping"
    git(@main, "worktree", "prune", "--expire", "now")
    File.symlink("missing", @linked)
    capture_io { @registry.run("prune") { flunk } }
    File.unlink(@linked)
    removed = []
    2.times { @registry.run("prune") { |entry| removed << entry.fetch("identity") } }
    assert_equal [ @tree.identity ], removed
  end

  def test_replacement_can_only_be_reclaimed_by_its_own_setup
    @registry.run("prune")
    before = entries
    git(@main, "worktree", "remove", @linked)
    git(@main, "worktree", "add", "--detach", @linked)
    @registry.run("prune") { flunk }
    replacement = Railtree::Registry.new(Railtree::GitWorktree.new(@linked), @config)
    assert_raises(Railtree::Error) { replacement.run("archive") { flunk } }
    assert_raises(RuntimeError) { replacement.run("prepare") { raise "busy" } }
    assert_equal before, entries
    removed = []
    2.times { replacement.run("prepare") { |entry| removed << entry.fetch("identity") } }
    assert_equal [ @tree.identity ], removed
    refute_equal before, entries
  end

  def test_missing_instance_on_configured_checkout_does_not_authorize_replacement
    @registry.run("prune")
    @store.touch(@store.setup_marker_path(@tree))
    File.unlink(@store.checkout_state_path(@tree))
    assert_raises(Railtree::Error) { @linked_registry.run("prepare") { flunk } }
  end

  def test_rejects_corrupt_wrong_version_and_mismatched_identity_registries
    @registry.run("prune")
    original = File.read(@file)
    wrong_id = JSON.parse(original)
    wrong_id["worktrees"][@linked]["identity"].sub!(/\Afeature/, "wrong")
    wrong_version = JSON.parse(original).merge("version" => 1)
    git(@main, "worktree", "remove", @linked)
    [ JSON.generate(wrong_id), JSON.generate(wrong_version), "{", "[]" ].each do |bad|
      File.write(@file, bad)
      assert_raises(Railtree::Error) { @registry.run("prune") { flunk } }
      assert_equal bad, File.read(@file)
    end
  end

  def test_incomplete_inventory_and_failed_git_abort_without_cleanup
    @registry.run("prune")
    before = entries
    def @main_tree.inventory = super.take(1)
    assert_raises(Railtree::Error) { @registry.run("prune") { flunk } }
    File.unlink(File.join(@main, ".git/HEAD"))
    assert_raises(Railtree::Error) { @registry.run("prune") { flunk } }
    assert_equal before, entries
  end

  def test_rechecks_after_discovery_and_protects_moved_checkouts
    @registry.run("prune")
    git(@main, "worktree", "remove", @linked)
    capture_io do
      assert_raises(Railtree::Error) do
        @registry.run("prune") do |_, verify|
          git(@main, "worktree", "add", "--detach", @linked)
          verify.call
          flunk
        end
      end
    end
    assert entries.key?(@linked)
    @linked_registry.run("prepare") { }
    git(@main, "worktree", "move", @linked, "#{@linked}-moved")
    capture_io do
      assert_raises(Railtree::Error) { @registry.run("prune") { flunk } }
    end
    assert entries.key?(@linked)
  end

  def test_setup_warns_for_an_unrelated_failure_and_concurrent_pruners_retry_once
    other = "#{@linked}-second"
    git(@main, "worktree", "add", "--detach", other)
    @registry.run("prune")
    git(@main, "worktree", "remove", other)
    _, warning = capture_io { @linked_registry.run("prepare") { raise "busy" } }
    assert_includes warning, "busy"
    assert entries.key?(other)
    capture_io do
      assert_raises(Railtree::Error) { @registry.run("prune") { raise "busy" } }
    end
    removed = Queue.new
    threads = [ [ @registry, "prune" ], [ @linked_registry, "prepare" ] ].map do |registry, action|
      Thread.new { registry.run(action) { |entry| removed << entry.fetch("identity") } }
    end
    threads.each(&:value)
    assert_equal 1, removed.size
    assert_equal [ @linked ], entries.keys
  end

  private
    def entries = JSON.parse(File.read(@file)).fetch("worktrees")
end
