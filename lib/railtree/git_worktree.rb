require "digest"
require "fileutils"
require "pathname"

module Railtree
  class GitWorktree
    attr_reader :root, :app_root

    def initialize(root)
      @app_root = File.realpath(root)
      checkout = Pathname.new(@app_root).ascend.find { |dir| dir.join(".git").exist? }
      @root = checkout ? checkout.to_s : @app_root
    end

    def linked?
      git_paths.first != git_paths.last
    end

    # Registry entries outlive their directories, so accept an already canonical path.
    # Keep the slug compact (8 chars + 8-char hash = max 17 bytes) to stay comfortably
    # within PostgreSQL's 56-byte parallel test database identifier budget.
    def self.identity_for(path)
      name = File.basename(path).downcase.gsub(/[^a-z0-9]+/, "_").sub(/\A_+/, "")[0, 8].sub(/_+\z/, "")
      "#{name.empty? ? "worktree" : name}_#{Digest::SHA256.hexdigest(path)[0, 8]}"
    end

    def identity = self.class.identity_for(root)

    def git_dir
      raise Error, "Not a Git checkout: #{root}" unless git_paths.first
      git_paths.first
    end

    def common_dir
      raise Error, "Not a Git checkout: #{root}" unless git_paths.last
      git_paths.last
    end

    def inventory
      output = git_output("worktree", "list", "--porcelain", "-z")
      records = output.split("\0\0").map { |record| record.split("\0") }
      unless output.end_with?("\0\0") && records.any? && records.all? { |record| record.first&.start_with?("worktree ") }
        raise Error, "Incomplete Git worktree inventory"
      end
      records
    end

    def service_name(base_name)
      linked? ? "#{identity.tr("_", "-")}.#{base_name}" : base_name
    end

    def main_root
      main = inventory.first
      main.first.delete_prefix("worktree ") unless main.include?("bare")
    end

    def link_file(relative_path)
      return false unless linked?

      parts = Pathname(relative_path).each_filename.to_a
      if Pathname(relative_path).absolute? || parts.empty? || (parts & %w[. .. .git]).any? ||
          %w[storage tmp log].include?(parts.first) || relative_path.match?(/\.sqlite3?(?:-wal|-shm)?\z/i)
        raise Error, "Only link app-relative configuration files. Keep writable data in this checkout."
      end
      destination = File.join(app_root, relative_path)
      Pathname(destination).parent.ascend do |parent|
        break if parent.to_s == app_root
        raise Error, "Cannot link through a symlink: #{relative_path}" if parent.symlink?
      end
      return false if File.exist?(destination) || File.symlink?(destination)

      main = main_root
      return false unless main

      main_app = File.join(main, app_root.delete_prefix(root)).delete_suffix("/")
      source = File.join(main_app, relative_path)
      return false unless File.file?(source)
      unless File.realpath(source).start_with?("#{main_app}/")
        raise Error, "Link source must be inside the main application"
      end

      FileUtils.mkdir_p(File.dirname(destination))
      File.symlink(source, destination)
      true
    end

    # Absolute path for per-worktree state inside the Git directory.
    def git_path(name)
      File.join(git_dir, name)
    end

    private
      # Resolve gitdir and commondir directly in Ruby to avoid spawning a git
      # subprocess on every development/test Rails boot.
      def git_paths
        @git_paths ||= resolve_git_paths
      end

      def resolve_git_paths
        dot_git = File.join(root, ".git")
        return [ nil, nil ] unless File.exist?(dot_git)

        if File.directory?(dot_git)
          dir = File.realpath(dot_git)
          return [ dir, dir ]
        end

        if File.file?(dot_git)
          content = File.read(dot_git)
          unless (match = /\Agitdir:\s*(.+?)\s*\z/.match(content))
            raise Error, "Cannot inspect Git worktree at #{root}; check that Git is installed and the checkout is intact"
          end
          raw_git_dir = File.expand_path(match[1], root)
          unless File.directory?(raw_git_dir)
            raise Error, "Cannot inspect Git worktree at #{root}; check that Git is installed and the checkout is intact"
          end
          resolved_git_dir = File.realpath(raw_git_dir)

          commondir_file = File.join(resolved_git_dir, "commondir")
          common = if File.file?(commondir_file)
            File.expand_path(File.read(commondir_file).chomp, resolved_git_dir)
          else
            # Submodules and separate Git directories own their object store.
            # A linked checkout with a missing commondir does not.
            resolved_git_dir
          end
          unless File.directory?(File.join(common, "objects")) && File.directory?(File.join(common, "refs"))
            raise Error, "Cannot inspect Git worktree at #{root}; check that the Git common directory is intact"
          end
          resolved_common_dir = File.realpath(common)
          if resolved_common_dir == resolved_git_dir && File.exist?(File.join(resolved_git_dir, "gitdir"))
            raise Error, "Cannot inspect Git worktree at #{root}; missing or invalid commondir"
          end
          return [ resolved_git_dir, resolved_common_dir ]
        end

        raise Error, "Cannot inspect Git worktree at #{root}; check that Git is installed and the checkout is intact"
      end

      def git_output(*arguments)
        output = IO.popen([ "git", "-C", root, *arguments ], err: File::NULL, &:read)
        raise Error, "Cannot inspect Git worktree at #{root}; check that Git is installed and the checkout is intact" unless $?.success?

        output
      end
  end
end
