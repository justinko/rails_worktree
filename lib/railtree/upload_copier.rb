require "fileutils"
require "tmpdir"

module Railtree
  # Runs under the setup lock. Read from the verified database connection, never
  # the application's primary pool (the destination does not exist yet).
  class UploadCopier
    BATCH_SIZE = 500

    def initialize(tree)
      @tree = tree
      @disks = {}
      @created = {}
      @copied = @bytes = @existing = @missing = 0
    end

    def validate!(connection)
      each_upload(connection, &method(:check_file))
    end

    def copy!(connection)
      @existing = @missing = 0
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      each_upload(connection) do |source, target, byte_size, checksum|
        original = check_file(source, target, byte_size, checksum)
        next unless original

        stage(source, target, original)
        @copied += 1
        @bytes += original.size
      end
      @elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start
    end

    def report
      warn "Warning: cloned attachments reference non-local or unknown storage. These objects may still be shared." if @shared
      warn "Warning: secondary mirrors are not copied and may share uploads." if @mirrors
      return if @copied + @existing + @missing == 0

      puts "Copied #{@copied} local #{uploads(@copied)} (#{@bytes} bytes) in #{@elapsed.round(3)}s"
      puts "Skipped #{@existing} identical local #{uploads(@existing)}" if @existing.positive?
      warn "Warning: #{@missing} missing source #{uploads(@missing)}" if @missing.positive?
    end

    # Do not remove a file that has since been replaced or edited.
    def rollback
      @created.each do |path, original|
        current = file_stat(@tree.root, path)
        next unless current && same_file?(current, original)
        File.unlink(path)
      rescue Error, SystemCallError => error
        warn "Could not undo local upload copy: #{error.message}"
      end
    end

    private
      def uploads(count) = count == 1 ? "upload" : "uploads"

      def same_file?(current, original)
        current.dev == original.dev && current.ino == original.ino &&
          current.mtime == original.mtime && current.size == original.size
      end

      # Loading Blob runs the engine's service initializer, including every
      # secondary of a default Mirror. Use Rails naming until the app loads it.
      def blob_table
        return ActiveStorage::Blob.table_name unless ActiveStorage.autoload?(:Blob)

        record = ActiveStorage::Record
        name = record.pluralize_table_names ? "blob".pluralize : "blob"
        "#{record.full_table_name_prefix}#{name}#{record.full_table_name_suffix}"
      end

      def each_upload(connection)
        return unless defined?(ActiveStorage::Blob)
        table = blob_table
        return unless connection.table_exists?(table)
        quoted_table = connection.quote_table_name(table)
        quoted_pk = connection.quote_column_name(connection.primary_key(table) || "id")

        last_id = nil
        loop do
          rows = connection.select_rows(<<~SQL)
            SELECT #{quoted_pk}, key, service_name, byte_size, checksum FROM #{quoted_table}
            #{"WHERE #{quoted_pk} > #{connection.quote(last_id)}" if last_id}
            ORDER BY #{quoted_pk} LIMIT #{BATCH_SIZE}
          SQL
          rows.each do |_, key, name, byte_size, checksum|
            disk = @disks.fetch(name) { @disks[name] = local_disk(name) }
            next unless disk

            if key.blank? || key.start_with?("/") || key.split("/").intersect?(%w[. .. .git])
              raise Error, "Invalid local upload key"
            end
            target = File.expand_path(disk.path_for(key))
            unless target.start_with?("#{File.expand_path(disk.root)}/")
              raise Error, "Invalid local upload path"
            end
            source = File.join(@main, target.delete_prefix(@tree.root))
            yield source, target, byte_size, checksum
          end
          break if rows.size < BATCH_SIZE
          last_id = rows.last.first
        end
      rescue SystemCallError => error
        raise Error, "Cannot copy local uploads: #{error.message}"
      end

      def service_configurations
        configured = Rails.application.config.active_storage.service_configurations
        return configured if configured

        file = Rails.root.join("config/storage/#{Rails.env}.yml")
        file = Rails.root.join("config/storage.yml") unless file.exist?
        raise Error, "Missing Active Storage configuration in #{file}" unless file.exist?

        ActiveSupport::ConfigurationFile.parse(file) || {}
      end

      def service_type(name)
        @settings.dig(name, "service").to_s.camelize
      end

      def local_disk(name)
        # Mirrors read from their primary. Fetching the mirror itself would
        # instantiate all its destinations, including remote services.
        @settings ||= service_configurations.with_indifferent_access
        visited = []
        while service_type(name) == "Mirror"
          raise Error, "Circular Active Storage mirror #{name}" if visited.include?(name)
          @mirrors = true if Array(@settings.dig(name, "mirrors")).any?
          visited << name
          name = @settings.dig(name, "primary")
        end
        unless service_type(name) == "Disk"
          @shared = true
          return
        end

        disk = ActiveStorage::Service.configure(name, @settings)
        @main ||= @tree.main_root
        unless @main && File.realpath(@main) == @main && @main != @tree.root
          raise Error, "Cannot locate the main checkout for uploads. Set database.clone.copy_uploads: false to skip."
        end
        root = File.expand_path(disk.root)
        unless root.start_with?("#{@tree.app_root}/") && !disk.root.to_s.split("/").include?("..")
          raise Error, "Active Storage disk root must be inside this checkout's application"
        end
        source = File.join(@main, root.delete_prefix(@tree.root))
        if root.start_with?("#{source}/") || source.start_with?("#{root}/") || root == source
          raise Error, "Main and worktree upload directories overlap"
        end
        disk
      end

      def check_file(source, target, byte_size, checksum)
        original = file_stat(@main, source)
        existing = file_stat(@tree.root, target, check_writable: true)
        if existing
          identical = existing.nlink == 1 &&
            (original ? FileUtils.compare_file(source, target) : matches_blob?(target, existing, byte_size, checksum))
          unless identical
            raise Error, "Refusing conflicting local upload #{target}"
          end
          @existing += 1
        elsif !original
          @missing += 1
        else
          raise Error, "Cannot read local upload #{source}" unless File.readable?(source)
          return original
        end
        nil
      end

      def matches_blob?(target, existing, byte_size, checksum)
        existing.size == byte_size && checksum.present? &&
          ActiveStorage.checksum_implementation.file(target).base64digest == checksum
      end

      # Walk from the checkout root, including the app directory in a monorepo.
      # A realpath check on the final file alone would miss dangling symlinks.
      # When checking a destination path, also verify the deepest existing
      # parent directory is writable before dropping databases on reset.
      def file_stat(root, path, check_writable: false)
        raise Error, "Upload outside checkout" unless path.start_with?("#{root}/")
        current = root
        path.delete_prefix("#{root}/").split("/").each do |part|
          raise Error, "Invalid upload path" if %w[. .. .git].include?(part)
          parent = current
          current = File.join(current, part)
          stat = File.lstat(current)
          raise Error, "Refusing symlink in upload path #{current}" if stat.symlink?
          return stat if current == path && stat.file?
          raise Error, "Unexpected upload path #{current}" unless current != path && stat.directory?
        rescue Errno::ENOENT
          if check_writable && !File.writable?(parent)
            raise Error, "Cannot write local uploads in #{parent}"
          end
          return nil
        end
      end

      def stage(source, target, original)
        parent = File.dirname(target)
        FileUtils.mkdir_p(parent)
        Dir.mktmpdir(".railtree-", parent) do |directory|
          staged = File.join(directory, "upload")
          copy_file(source, staged)
          stat = File.lstat(staged)
          unless stat.file? && stat.size == original.size && same_file?(File.lstat(source), original)
            raise Error, "Local upload changed while copying #{source}"
          end
          File.chmod(0o600, staged)

          # Reserve the target exclusively before the atomic rename. If a file
          # appeared while copying, leave it alone and abort publication.
          Thread.handle_interrupt(Interrupt => :never) do
            File.open(target, File::WRONLY | File::CREAT | File::EXCL, 0o600) do
              begin
                File.rename(staged, target)
              rescue SystemCallError
                File.unlink(target)
                raise
              end
            end
            @created[target] = stat
          end
        end
      end

      def copy_file(source, staged)
        option = case RUBY_PLATFORM
        when /darwin/ then "-c"
        when /linux/ then "--reflink=auto"
        end
        return if option && system("/bin/cp", "-P", option, source, staged, err: File::NULL)

        FileUtils.rm_f(staged)
        File.open(source, File::RDONLY | File::NOFOLLOW) do |input|
          File.open(staged, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |output| IO.copy_stream(input, output) }
        end
      end
  end
end
