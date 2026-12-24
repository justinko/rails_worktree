require "active_support/core_ext/file/atomic"
require "json"
require "securerandom"

module Railtree
  # Shared by all branches of one clone. Keep the lock separate from the file
  # being atomically replaced, including while a callback or DROP is in flight.
  class Registry
    UUID = /\A[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\z/
    CLONE_PREFIX = "clone-v2:"

    def self.primary_clone?(entry)
      entry.fetch("instance").start_with?(CLONE_PREFIX)
    end

    def initialize(tree, config)
      @tree = tree
      @config = config
      @root = tree.root
      @common = tree.common_dir
      @file = File.join(@common, "#{config.name}-worktrees.json")
      @marker = "#{config.name}-instance"
    end

    # 0.1.x ignores additional JSON fields, but requires bare UUIDs both in
    # the registry and on discovery. Protect even an unregistered checkout
    # from later registration by an old branch without opting it into pruning.
    def protect_primary_clone(server)
      locked do |entries|
        _, live = inventory(register: true)
        checkout = live.fetch(@root)
        entry = entries[@root]
        if entry && (!same_checkout?(entry, checkout) || (entry["server"] && entry["server"] != server))
          raise Error, "Checkout or PostgreSQL server changed before publishing clone"
        end
        instance = CLONE_PREFIX + checkout.fetch("instance").delete_prefix(CLONE_PREFIX)
        if entry && entry["instance"] != instance
          entry["instance"] = instance
          save(entries)
        end
        if checkout["instance"] != instance
          File.atomic_write(@tree.git_path(@marker)) { |file| file.write(instance) }
        end
      end
    end

    # A one-time override can leave a copy in a normally fresh checkout.
    def copied_primary?
      locked do |entries|
        entry = entries[@root]
        next true if entry && Registry.primary_clone?(entry)
        marker = @tree.git_path(@marker)
        next false if missing?(marker)
        read_instance(marker, @root).start_with?(CLONE_PREFIX)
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
          raise Error, "Custom setup did not register this PostgreSQL checkout. Run bin/rails db:prepare inside setup_command or disable pruning."
        end
      end
    end

    # Without a block, register live checkouts and check whether Rails is needed.
    # The Rails process repeats discovery under the same lock before doing any work.
    def run(action)
      locked do |entries|
        paths, live = inventory(register: true)
        if (live.keys - entries.keys).any?
          live.each { |path, checkout| entries[path] ||= checkout }
          save(entries)
        end

        targets = candidates(action, entries, paths, live)
        return targets unless block_given?

        failed = false
        targets.each do |path|
          entry = entries.fetch(path)
          verify = -> { verify!(path, entry, live[path], action) }
          begin
            verify.call
            yield entry, verify
          rescue StandardError => error
            raise if path == @root
            warn "Could not clean up #{path}: #{error.message}"
            failed = true
            next
          end

          # Orca may archive again before removing the checkout. Keep its
          # verified cluster and roles until prune confirms removal.
          if action == "archive"
            verify.call
            clear_clone_protection(entries, entry)
            next
          end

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
      # Only after verified removal. Write the marker first so a retry can
      # recognize a still-prefixed registration after an interruption.
      def clear_clone_protection(entries, entry)
        return unless Registry.primary_clone?(entry)

        instance = entry.fetch("instance").delete_prefix(CLONE_PREFIX)
        File.atomic_write(@tree.git_path(@marker)) { |file| file.write(instance) }
        if entries.key?(@root)
          entry["instance"] = instance
          save(entries)
        end
      end

      def locked
        DatabaseUrls.require_isolation!
        File.open("#{@file}.lock", "a") do |lock|
          raise Error, "Cannot lock worktree registry" unless lock.flock(File::LOCK_EX)
          yield read
        end
      end

      def same_checkout?(entry, checkout)
        # A retry after interruption between the registry and marker writes
        # still refers to the original instance, never a replacement checkout.
        checkout && entry["identity"] == checkout["identity"] &&
          (entry["instance"] == checkout["instance"] || entry["instance"] == CLONE_PREFIX + checkout["instance"])
      end

      def read_instance(marker, path)
        unless File.file?(marker) && !File.symlink?(marker) && valid_instance?(instance = File.read(marker))
          raise Error, "Cannot verify checkout instance for #{path}"
        end
        instance
      end

      def valid_instance?(value)
        value.is_a?(String) && UUID.match?(value.delete_prefix(CLONE_PREFIX))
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
          if paths.include?(path) || !missing?(path)
            warn "Keeping #{path}: still registered in Git or present on disk"
          else
            targets << path
          end
        end
        targets
      end

      def read
        return {} if missing?(@file)
        raise Error, "Unexpected registry file" if File.symlink?(@file) || !File.file?(@file)
        entries = JSON.parse(File.read(@file))
        unless entries.is_a?(Hash) && entries.all? { |path, entry|
          File.absolute_path(path) == path && entry.is_a?(Hash) &&
            valid_instance?(entry["instance"]) && entry["identity"] == GitWorktree.identity_for(path) &&
            valid_database_settings?(entry)
        }
          raise Error, "Invalid worktree registration in #{@file}"
        end
        entries
      rescue JSON::ParserError
        raise Error, "Invalid worktree registry: #{@file}"
      end

      def valid_database_settings?(entry)
        return true unless entry.key?("server") || entry.key?("databases")

        entry["server"].is_a?(String) && entry["server"].match?(/\A\d+\z/) &&
          entry["databases"].is_a?(Array) && entry["databases"].all? { |role| role.is_a?(String) && role.match?(/\A[a-z0-9_]+\z/) }
      end

      def save(entries)
        File.atomic_write(@file) { |file| file.write(JSON.generate(entries)) }
      end

      def missing?(path)
        File.lstat(path)
        false
      rescue Errno::ENOENT
        true
      end

      def inventory(register: false)
        paths = @tree.inventory.map { |record| record.first.delete_prefix("worktree ") }
        linked = paths.drop(1)
        directories = File.join(@common, "worktrees")
        count = missing?(directories) ? 0 : Dir.children(directories).count { |name| File.directory?(File.join(directories, name)) }
        unless paths.include?(@root) && linked.include?(@root) == @tree.linked? &&
            paths.uniq == paths && count == linked.size && paths.all? { |path| File.absolute_path(path) == path }
          raise Error, "Incomplete Git worktree inventory"
        end

        live = {}
        linked.each do |path|
          next if missing?(path)
          tree = GitWorktree.new(path)
          unless tree.root == path && File.file?(File.join(path, ".git")) &&
              File.dirname(tree.git_dir) == directories && tree.common_dir == @common
            raise Error, "Unexpected Git directory for #{path}"
          end
          marker = File.join(tree.git_dir, @marker)
          if register && missing?(marker)
            File.atomic_write(marker) { |file| file.write(SecureRandom.uuid) }
          end
          live[path] = { "instance" => read_instance(marker, path), "identity" => tree.identity }
        end
        [ paths, live ]
      end

      def verify!(path, entry, checkout, action, registered: entry)
        paths, live = inventory
        raise Error, "Registration changed for #{path}" unless read[path] == registered
        instance = entry.fetch("instance").delete_prefix(CLONE_PREFIX)
        if paths.any? { |other| other != path && GitWorktree.identity_for(other) == entry["identity"] } ||
            live.any? { |other, record| other != path && record["instance"].delete_prefix(CLONE_PREFIX) == instance }
          raise Error, "Another worktree may own the databases for #{path}"
        end

        if path != @root
          raise Error, "Worktree reappeared at #{path}" unless !paths.include?(path) && missing?(path)
        elsif !checkout || live[path] != checkout
          raise Error, "Checkout changed during cleanup"
        elsif action == "archive"
          raise Error, "Checkout registration changed" unless same_checkout?(entry, checkout)
        elsif same_checkout?(entry, checkout) || !missing?(Setup.marker_path(@tree, @config))
          raise Error, "Cannot verify checkout replacement at #{path}"
        end
      end
  end
end
