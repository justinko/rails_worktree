require "securerandom"
require_relative "state_store"

module Railtree
  # Shared by all branches of one clone. Stored under <common_dir>/railtree/<app>/registry.json
  # with an exclusive lock file separate from the atomically replaced JSON file.
  class Registry
    SCHEMA_VERSION = 2
    UUID = /\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/

    def self.primary_clone?(entry)
      entry["primary_clone"] == true
    end

    def initialize(tree, config)
      @tree = tree
      @config = config
      @root = tree.root
      @common = tree.common_dir
      @store = StateStore.new(tree, config)
    end

    # A claim records checkout continuity. It never grants permission to drop a
    # database. Only a verified PostgreSQL registration can do that.
    def self.configuration_marker(tree)
      relative = tree.app_root.delete_prefix(tree.root)
      tree.git_path("railtree/configured/#{Digest::SHA256.hexdigest(relative)}")
    end

    def claim!(adopt: nil, inspect_only: false)
      return unless @tree.linked? && @config.database?
      return check_claim(read, inspect_only: true) if inspect_only

      locked { |entries| check_claim(entries, adopt:) }
    end

    class Replacement < Error; end

    def registered_server?
      read.dig(@root, "server")
    end

    def protect_primary_clone(server)
      locked do |entries|
        _, live = inventory(register: true)
        checkout = live.fetch(@root)
        entry = entries[@root]
        if entry && (!same_checkout?(entry, checkout) || (entry["server"] && entry["server"] != server))
          raise Error, "Checkout or PostgreSQL server changed before publishing clone"
        end
        if entry && !entry["primary_clone"]
          entry["primary_clone"] = true
          save(entries)
        end
        claim = @store.read_json(claim_path(@root), invalid_message: "Invalid checkout claim")
        @store.write_json(claim_path(@root), claim.merge("primary_clone" => true)) if claim
        unless checkout["primary_clone"]
          write_checkout_state(@tree, checkout.fetch("instance"), primary_clone: true)
        end
      end
    end

    # A one-time override can leave a copy in a normally fresh checkout.
    def copied_primary?
      locked do |entries|
        entry = entries[@root]
        next true if entry && Registry.primary_clone?(entry)

        path = @store.checkout_state_path(@tree)
        next false if @store.missing?(path)
        read_checkout_state(path, @root).fetch("primary_clone")
      end
    end

    # A reset may be requested without opting in to pruning. Verify the
    # current checkout throughout, including any prior registration.
    def reset
      locked do |entries|
        _, live = inventory(register: true)
        checkout = live.fetch(@root)
        registered = entries[@root]
        entry = registered || checkout
        verify = -> { verify!(@root, entry, checkout, "archive", registered:) }
        verify.call
        yield entry, verify
        verify.call

        clear_clone_protection(entries, entry)
      end
    end

    # Discovery records the checkout identity and UUID. Only setup inside
    # that same instance can bind it to a PostgreSQL cluster.
    def record_setup(server, roles, setup_id: nil)
      locked do |entries|
        entry = entries.fetch(@root)
        _, live = inventory
        unless same_checkout?(entry, live.fetch(@root))
          raise Error, "Checkout changed before database preparation"
        end
        if entry.key?("server") && entry["server"] != server
          raise Error, "PostgreSQL server changed for #{@root}"
        end

        updated = entry.merge("server" => server, "databases" => entry.fetch("databases", []) | roles)
        updated["setup_id"] = setup_id if setup_id
        raise Error, "Invalid PostgreSQL server or roles for #{@root}" unless valid_database_settings?(updated)
        return if entry == updated
        entries[@root] = updated
        save(entries)
      end
    end

    # A registration from a previous run cannot confirm what a custom script
    # prepared this time, even when the checkout is still the same.
    def verify_setup!(setup_id)
      locked do |entries|
        entry = entries[@root]
        _, live = inventory
        unless entry && entry["server"] && entry["setup_id"] == setup_id && same_checkout?(entry, live[@root])
          raise Error, "Custom setup did not register this PostgreSQL checkout. Run bin/rails db:prepare inside setup.command or disable pruning."
        end
      end
    end

    # Without a block, register live checkouts and return candidate paths.
    # With dry_run: true, verify candidates and yield without modifying registry state.
    def run(action, dry_run: false)
      locked do |entries|
        paths, live = inventory(register: !dry_run, allow_unregistered: dry_run)
        if !dry_run && (live.keys - entries.keys).any?
          live.each { |path, checkout| entries[path] ||= checkout }
          save(entries)
        end

        targets = candidates(action, entries, paths, live)
        return targets unless block_given?

        failed = false
        targets.each do |path|
          entry = entries.fetch(path)
          verify = -> { verify!(path, entry, live[path], action, allow_unregistered: dry_run) }
          begin
            verify.call
            yield entry, verify
          rescue StandardError => error
            raise if path == @root
            warn "Could not clean up #{path}: #{error.message}"
            failed = true
            next
          end

          next if dry_run

          # Orca may archive again before removing the checkout. Keep its
          # verified cluster and roles until prune confirms removal.
          if action == "archive"
            verify.call
            clear_clone_protection(entries, entry)
            next
          end

          FileUtils.rm_f(claim_path(path))
          if path == @root && action == "prepare"
            entries[path] = live.fetch(path)
          else
            entries.delete(path)
          end
          save(entries)
        end
        raise Error, "Some worktree databases could not be pruned" if failed && action != "prepare"
      end
    end

    private
      def check_claim(entries, adopt: nil, inspect_only: false)
        state_path = @store.checkout_state_path
        state = read_checkout_state(state_path, @root) unless @store.missing?(state_path)
        claim = @store.read_json(claim_path(@root), invalid_message: "Invalid checkout claim")
        entry = entries[@root]
        if claim && !(claim.is_a?(Hash) && valid_uuid?(claim["instance"]) && claim["path"] == @root)
          raise Error, "Invalid checkout claim or worktree identity collision"
        end
        if entries.any? { |path, item| path != @root && item["identity"] == @tree.identity }
          raise Error, "Another checkout has the same worktree identity"
        end
        if adopt
          unless adopt == @tree.identity && (claim || entry) && !entry&.key?("server") &&
              @store.missing?(@store.setup_marker_path)
            raise Error, "Cannot adopt this checkout. Check its identity and existing database registration."
          end
        elsif [entry, claim].compact.any? { |owner| owner["instance"] != state&.fetch("instance") }
          raise Replacement, "Previous checkout owns these databases. Run bin/worktree setup for verified cleanup " \
            "or review the databases before bin/worktree adopt #{@tree.identity}."
        end
        return !!(claim || entry) if inspect_only

        instance = state ? state.fetch("instance") : SecureRandom.uuid
        copied = [state, claim, entry].compact.any? { |record| Registry.primary_clone?(record) }
        write_checkout_state(@tree, instance, primary_clone: copied) if adopt || !state
        if adopt && entry
          entries[@root] = entry.merge("instance" => instance, "primary_clone" => copied)
          save(entries)
        end
        unless claim && !adopt
          @store.write_json(claim_path(@root), { "instance" => instance, "path" => @root, "primary_clone" => copied })
        end
        marker = self.class.configuration_marker(@tree)
        @store.touch(marker) if @store.missing?(marker)
        true
      end

      def claim_path(path)
        File.join(@store.shared_dir, "claims", "#{GitWorktree.identity_for(path)}.json")
      end

      # Only after verified removal. Clear checkout state first so a retry can
      # recognize a still-protected registration after an interruption.
      def clear_clone_protection(entries, entry)
        return unless Registry.primary_clone?(entry)

        claim = @store.read_json(claim_path(@root), invalid_message: "Invalid checkout claim")
        @store.write_json(claim_path(@root), claim.merge("primary_clone" => false)) if claim
        write_checkout_state(@tree, entry.fetch("instance"), primary_clone: false)
        if entries.key?(@root)
          entry["primary_clone"] = false
          save(entries)
        end
      end

      def locked
        DatabaseUrls.require_isolation!
        @store.with_lock(@store.registry_lock_path, "Cannot lock worktree registry") do
          yield read
        end
      end

      def same_checkout?(entry, checkout)
        checkout && entry["identity"] == checkout["identity"] && entry["instance"] == checkout["instance"]
      end

      def read_checkout_state(path, root_path)
        data = @store.read_json(path, invalid_message: "Cannot verify checkout instance for #{root_path}")
        unless data.is_a?(Hash) && data["version"] == SCHEMA_VERSION &&
            valid_uuid?(data["instance"]) && (data["primary_clone"] == true || data["primary_clone"] == false)
          raise Error, "Cannot verify checkout instance for #{root_path}"
        end
        data
      end

      def write_checkout_state(tree, instance, primary_clone:)
        @store.write_json(@store.checkout_state_path(tree), {
          "version" => SCHEMA_VERSION,
          "instance" => instance,
          "primary_clone" => primary_clone
        })
      end

      def valid_uuid?(value)
        value.is_a?(String) && UUID.match?(value)
      end

      def candidates(action, entries, paths, live)
        if action == "archive"
          raise Error, "Only a linked worktree can be archived" unless live.key?(@root)
          return [ @root ]
        end

        targets = []
        if action == "prepare"
          raise Error, "Missing current linked worktree" unless live.key?(@root)
          targets << @root unless same_checkout?(entries[@root], live[@root])
        end
        entries.each_key do |path|
          next if live.key?(path)
          if paths.include?(path) || !@store.missing?(path)
            warn "Keeping #{path}: still registered in Git or present on disk"
          else
            targets << path
          end
        end
        targets
      end

      def read
        data = @store.read_json(@store.registry_path, invalid_message: "Invalid worktree registry: #{@store.registry_path}")
        return {} if data.nil?

        unless data.is_a?(Hash) && data["version"] == SCHEMA_VERSION && data["worktrees"].is_a?(Hash)
          raise Error, "Invalid worktree registry: #{@store.registry_path}"
        end

        entries = data["worktrees"]
        unless entries.all? { |path, entry|
          File.absolute_path(path) == path && entry.is_a?(Hash) &&
            valid_uuid?(entry["instance"]) && entry["identity"] == GitWorktree.identity_for(path) &&
            (entry["primary_clone"] == true || entry["primary_clone"] == false) &&
            valid_database_settings?(entry)
        }
          raise Error, "Invalid worktree registration in #{@store.registry_path}"
        end
        entries
      end

      def valid_database_settings?(entry)
        return true unless entry.key?("server") || entry.key?("databases")

        entry["server"].is_a?(String) && entry["server"].match?(/\A\d+\z/) &&
          entry["databases"].is_a?(Array) && entry["databases"].all? { |role| role.is_a?(String) && role.match?(/\A[a-z0-9_]+\z/) }
      end

      def save(entries)
        @store.write_json(@store.registry_path, { "version" => SCHEMA_VERSION, "worktrees" => entries })
      end

      def inventory(register: false, allow_unregistered: false)
        paths = @tree.inventory.map { |record| record.first.delete_prefix("worktree ") }
        linked = paths.drop(1)
        directories = File.join(@common, "worktrees")
        count = @store.missing?(directories) ? 0 : Dir.children(directories).count { |name| File.directory?(File.join(directories, name)) }
        unless paths.include?(@root) && linked.include?(@root) == @tree.linked? &&
            paths.uniq == paths && count == linked.size && paths.all? { |path| File.absolute_path(path) == path }
          raise Error, "Incomplete Git worktree inventory"
        end

        live = {}
        linked.each do |path|
          next if @store.missing?(path)
          tree = GitWorktree.new(path)
          unless tree.root == path && File.file?(File.join(path, ".git")) &&
              File.dirname(tree.git_dir) == directories && tree.common_dir == @common
            raise Error, "Unexpected Git directory for #{path}"
          end
          state_path = @store.checkout_state_path(tree)
          if @store.missing?(state_path)
            if register
              write_checkout_state(tree, SecureRandom.uuid, primary_clone: false)
            elsif allow_unregistered
              next
            end
          end
          state = read_checkout_state(state_path, path)
          live[path] = {
            "instance" => state.fetch("instance"),
            "identity" => tree.identity,
            "primary_clone" => state.fetch("primary_clone")
          }
        end
        [ paths, live ]
      end

      def verify!(path, entry, checkout, action, registered: entry, allow_unregistered: false)
        paths, live = inventory(allow_unregistered:)
        raise Error, "Registration changed for #{path}" unless read[path] == registered
        instance = entry.fetch("instance")
        if paths.any? { |other| other != path && GitWorktree.identity_for(other) == entry["identity"] } ||
            live.any? { |other, record| other != path && record["instance"] == instance }
          raise Error, "Another worktree may own the databases for #{path}"
        end

        if path != @root
          raise Error, "Worktree reappeared at #{path}" unless !paths.include?(path) && @store.missing?(path)
        elsif !checkout || live[path] != checkout
          raise Error, "Checkout changed during cleanup"
        elsif action == "archive"
          raise Error, "Checkout registration changed" unless same_checkout?(entry, checkout)
        elsif same_checkout?(entry, checkout) || !@store.missing?(@store.setup_marker_path(@tree))
          raise Error, "Cannot verify checkout replacement at #{path}"
        end
      end
  end
end
