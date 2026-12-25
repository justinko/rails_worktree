require "digest"
require "fileutils"
require "json"
require "securerandom"

module Railtree
  # Namespaced on-disk state inside Git's common and per-worktree directories:
  #
  #   <common_dir>/railtree/<app>/registry.json
  #   <common_dir>/railtree/<app>/registry.lock
  #   <common_dir>/railtree/<app>/templates/cache.lock
  #   <common_dir>/railtree/<app>/templates/<slot>-<server>-<oid>/
  #
  #   <git_dir>/railtree/<app>/checkout.json
  #   <git_dir>/railtree/<app>/setup
  #   <git_dir>/railtree/<app>/setup.lock
  #   <git_dir>/railtree/configured/<sha256(relative_app_root)>
  class StateStore
    attr_reader :worktree, :app_name

    # Records that a linked checkout was previously configured with Railtree,
    # even if config/railtree.yml is later deleted on another branch.
    def self.configuration_marker(tree)
      relative = tree.app_root.delete_prefix(tree.root)
      tree.git_path("railtree/configured/#{Digest::SHA256.hexdigest(relative)}")
    end

    def initialize(worktree, config_or_name)
      @worktree = worktree
      @app_name = config_or_name.is_a?(String) ? config_or_name : config_or_name.name
    end

    def shared_dir
      File.join(worktree.common_dir, "railtree", app_name)
    end

    def registry_path
      File.join(shared_dir, "registry.json")
    end

    def registry_lock_path
      File.join(shared_dir, "registry.lock")
    end

    def templates_dir
      File.join(shared_dir, "templates")
    end

    def template_lock_path
      File.join(templates_dir, "cache.lock")
    end

    def artifact_dir(slot, server, oid)
      File.join(templates_dir, "#{slot}-#{server}-#{oid}")
    end

    def checkout_dir(tree = worktree)
      File.join(tree.git_dir, "railtree", app_name)
    end

    def checkout_state_path(tree = worktree)
      File.join(checkout_dir(tree), "checkout.json")
    end

    def setup_marker_path(tree = worktree)
      File.join(checkout_dir(tree), "setup")
    end

    def setup_lock_path(tree = worktree)
      File.join(checkout_dir(tree), "setup.lock")
    end

    def with_lock(path, error_message)
      FileUtils.mkdir_p(File.dirname(path))
      raise Error, "Unexpected symlink at #{path}" if File.symlink?(path)

      File.open(path, "a") do |lock|
        raise Error, error_message unless lock.flock(File::LOCK_EX)
        yield
      end
    end

    def read_json(path, invalid_message:)
      return nil if missing?(path)
      raise Error, invalid_message if File.symlink?(path) || !File.file?(path)

      JSON.parse(File.read(path))
    rescue JSON::ParserError
      raise Error, invalid_message
    end

    def write_json(path, data)
      atomic_write(path, JSON.generate(data))
    end

    def atomic_write(path, content)
      FileUtils.mkdir_p(File.dirname(path))
      raise Error, "Unexpected symlink at #{path}" if File.symlink?(path)

      temp = "#{path}.tmp.#{Process.pid}.#{SecureRandom.hex(6)}"
      File.open(temp, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.write(content) }
      File.rename(temp, path)
    ensure
      File.unlink(temp) if temp && File.exist?(temp)
    end

    def touch(path)
      FileUtils.mkdir_p(File.dirname(path))
      raise Error, "Unexpected symlink at #{path}" if File.symlink?(path)

      FileUtils.touch(path)
    end

    def missing?(path)
      File.lstat(path)
      false
    rescue Errno::ENOENT
      true
    end
  end
end
