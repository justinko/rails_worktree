require "test_helper"
require "digest/md5"
require "railtree/registry"
require_relative "support/postgresql"

class UploadCopierTest < Minitest::Test
  include RepositoryFixture
  include PostgreSQL

  def setup
    super
    @source = database("development", nil)
    @target = database("development")
    create(@source, token: "main")
    connection(@source) do |db|
      db.exec("CREATE TABLE active_storage_blobs (id bigserial PRIMARY KEY, key text UNIQUE, service_name text, byte_size bigint, checksum text)")
    end
    configure(@linked)
  end

  def test_busy_clone_copies_multiple_disks_in_batches_after_preparation
    configure(@linked, "on_busy" => "dump")
    add_upload("aaaa", "one")
    add_upload("bbbb", "two", service: "covers")
    add_upload("cccc", "removed")
    connection(@source) do |db|
      db.exec("INSERT INTO active_storage_blobs (key, service_name) VALUES ('missing', 'local')")
      db.exec("INSERT INTO active_storage_blobs (key, service_name) SELECT 'photo' || i, 'remote' FROM generate_series(1, 500) i")
    end
    add_upload("dddd", "last")
    initializer(<<~RUBY)
      Rails.application.config.railtree.prepare_primary_clone = ->(db, _target) {
        db.execute("DELETE FROM active_storage_blobs WHERE key = 'cccc'")
      }
    RUBY
    connection(@source) do
      output = run_ok(@linked, "setup")
      assert_includes output, "pg_dump/pg_restore"
      assert_includes output, "Copied 3 local uploads"
      assert_includes output, "1 missing source upload"
    end
    assert_equal "one", File.read(path(@linked, "aaaa"))
    assert_equal "two", File.read(path(@linked, "bbbb", "covers"))
    assert_equal "last", File.read(path(@linked, "dddd"))
    refute File.exist?(path(@linked, "cccc"))
    File.write(path(@linked, "aaaa"), "edited")
    assert_equal "one", File.read(path(@main, "aaaa"))
    run_ok(@linked, "setup")
    assert_equal "edited", File.read(path(@linked, "aaaa"))
  end

  def test_reset_checks_conflicts_before_dropping_and_only_fills_missing_files
    add_upload("aaaa", "original")
    add_upload("bbbb", "keep")
    run_ok(@linked, "setup")
    connection(@target) { |db| db.exec("UPDATE resources SET token = 'edited'") }
    file = path(@linked, "aaaa")
    File.write(file, "local")
    saved = File.stat(path(@linked, "bbbb"))
    output, status = run_app(@linked, "reset")
    refute status.success?, output
    assert_includes output, "conflicting local upload"
    assert_equal "local", File.read(file)
    assert_equal "edited", connection(@target) { |db| db.exec("SELECT token FROM resources").getvalue(0, 0) }
    File.unlink(file)
    refute_includes run_ok(@linked, "setup"), "local uploads"
    refute File.exist?(file)
    output = run_ok(@linked, "reset")
    assert_includes output, "Skipped 1 identical local upload"
    assert_equal "original", File.read(file)
    assert_equal saved.ino, File.stat(path(@linked, "bbbb")).ino
  end

  def test_reused_path_keeps_previous_database_when_upload_validation_fails
    register_linked
    create(@target, token: "previous")
    add_upload("aaaa", "main file")
    remove_linked
    git(@main, "worktree", "add", "--detach", @linked)
    write_app(@linked)
    configure(@linked)
    write_config(@linked, "name" => @app, "database" => { "strategy" => "clone", "prune" => true })
    file = path(@linked, "aaaa")
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, "local file")
    output, status = run_app(@linked, "reset")
    refute status.success?, output
    assert_includes output, "conflicting local upload"
    assert_equal "local file", File.read(file)
    assert_equal "previous", connection(@target) { |db| db.exec("SELECT token FROM resources").getvalue(0, 0) }
    assert_empty names.grep(/\Arailtree_clone_/)
  end

  def test_reset_checks_the_prepared_clone_before_cleanup_and_publishes_it_once
    add_upload("aaaa", "cover", service: "covers")
    connection(@source) { |db| db.exec("UPDATE active_storage_blobs SET service_name = 'local'") }
    initializer(<<~'RUBY')
      Rails.application.config.railtree.prepare_primary_clone = ->(db, _target) {
        File.open(ENV.fetch("EVENTS"), "a") { |io| io.puts db.current_database }
        db.execute("UPDATE active_storage_blobs SET service_name = 'covers'")
      }
    RUBY
    env = { "CALLBACK" => "yes" }
    run_ok(@linked, "setup", env:)
    connection(@target) { |db| db.exec("UPDATE resources SET token = 'edited'") }
    file = path(@linked, "aaaa", "covers")
    File.write(file, "edited cover")
    snapshot = -> { @admin.exec("SELECT datname, oid FROM pg_database ORDER BY datname").values }
    before = snapshot.call
    File.write(@events, "")
    output, status = run_app(@linked, "reset", env:)
    refute status.success?, output
    assert_includes output, "conflicting local upload"
    assert_equal before, snapshot.call
    assert_equal "edited cover", File.read(file)
    assert File.exist?(@store.setup_marker_path)
    assert_match(/\Arailtree_clone_\w+\n\z/, File.read(@events))

    File.unlink(file)
    File.write(@events, "")
    run_ok(@linked, "reset", env:)
    assert_match(/\Arailtree_clone_\w+\nedited\nsetup\n\z/, File.read(@events))
    assert_equal "cover", File.read(file)
    assert_equal "local", connection(@source) { |db| db.exec("SELECT service_name FROM active_storage_blobs").getvalue(0, 0) }
    assert_empty names.grep(/\Arailtree_clone_/)
  end

  def test_reset_requires_verified_contents_when_only_the_destination_exists
    add_upload("aaaa", "cover")
    run_ok(@linked, "setup")
    File.unlink(path(@main, "aaaa"))
    file = path(@linked, "aaaa")
    snapshot = -> { @admin.exec("SELECT datname, oid FROM pg_database ORDER BY datname").values }
    before = snapshot.call
    [ "unrelated content", "wrong" ].each do |contents|
      File.write(file, contents)
      output, status = run_app(@linked, "reset")
      refute status.success?, output
      assert_includes output, "conflicting local upload"
      assert_equal before, snapshot.call
      assert_equal contents, File.read(file)
    end

    File.write(file, "cover")
    assert_includes run_ok(@linked, "reset"), "Skipped 1 identical local upload"
    assert_equal "cover", File.read(file)
  end

  def test_missing_source_cannot_authorize_a_destination_without_a_checksum
    add_upload("aaaa", "cover")
    connection(@source) { |db| db.exec("UPDATE active_storage_blobs SET checksum = NULL") }
    file = path(@linked, "aaaa")
    FileUtils.mkdir_p(File.dirname(file))
    File.rename(path(@main, "aaaa"), file)
    assert_refused("conflicting local upload")
    assert_equal "cover", File.read(file)
  end

  def test_no_blob_table_needs_no_storage_configuration
    connection(@source) { |db| db.exec("DROP TABLE active_storage_blobs") }
    File.unlink(File.join(@linked, "config/storage.yml"))
    assert_includes run_ok(@linked, "setup"), "Copied #{@source}"
  end

  def test_lazy_blob_uses_the_configured_prefix_and_inline_services
    add_upload("aaaa", "prefixed")
    connection(@source) { |db| db.exec("ALTER TABLE active_storage_blobs RENAME TO shop_blobs") }
    File.unlink(File.join(@linked, "config/storage.yml"))
    initializer(<<~'RUBY')
      def ActiveStorage.table_name_prefix = "shop_"
      Rails.application.config.active_storage.service_configurations = {
        local: { service: "Disk", root: Rails.root.join("storage") }
      }
    RUBY
    assert_includes run_ok(@linked, "setup"), "Copied 1 local upload"
    assert_equal "prefixed", File.read(path(@linked, "aaaa"))
  end

  def test_lowercase_disk_and_mirror_use_environment_configuration
    add_upload("aaaa", "direct")
    add_upload("bbbb", "mirrored")
    connection(@source) { |db| db.exec("UPDATE active_storage_blobs SET service_name = 'backup' WHERE key = 'bbbb'") }
    FileUtils.mkdir_p(File.join(@linked, "config/storage"))
    File.write(File.join(@linked, "config/storage/development.yml"), <<~YAML)
      local:
        service: disk
        root: <%= Rails.root.join("storage") %>
      backup:
        service: mirror
        primary: local
        mirrors: []
    YAML
    assert_includes run_ok(@linked, "setup"), "Copied 2 local uploads"
    assert_equal "direct", File.read(path(@linked, "aaaa"))
    assert_equal "mirrored", File.read(path(@linked, "bbbb"))
  end

  def test_mirrors_only_copy_the_download_primary_without_loading_remote_services
    initializer("Rails.application.config.active_storage.service = :local_mirror")
    add_upload("aaaa", "local")
    add_upload("bbbb", "secondary", service: "covers")
    File.open(File.join(@linked, "config/storage.yml"), "a") do |file|
      file.write(<<~YAML)
        local_mirror:
          service: Mirror
          primary: local
          mirrors: [covers, remote]
        remote_mirror:
          service: Mirror
          primary: remote
          mirrors: [covers]
      YAML
    end
    connection(@source) do |db|
      db.exec("UPDATE active_storage_blobs SET service_name = CASE key WHEN 'aaaa' THEN 'local_mirror' ELSE 'remote_mirror' END")
    end
    output = run_ok(@linked, "setup")
    assert_includes output, "Copied 1 local upload"
    assert_includes output, "may still be shared"
    assert_includes output, "secondary mirrors"
    assert_equal "local", File.read(path(@linked, "aaaa"))
    refute File.exist?(path(@linked, "bbbb", "covers"))
  end

  def test_reads_the_configured_blob_table_and_primary_key_on_the_temporary_connection
    add_upload("aaaa", "custom table")
    connection(@source) do |db|
      db.exec('ALTER TABLE active_storage_blobs RENAME COLUMN id TO blob_id')
      db.exec('ALTER TABLE active_storage_blobs RENAME TO "ShopBlobs"')
    end
    initializer(<<~'RUBY')
      Rails.application.config.after_initialize do
        ActiveStorage::Blob.table_name = "ShopBlobs"
        ActiveStorage::Blob.primary_key = "blob_id"
      end
    RUBY
    assert_includes run_ok(@linked, "setup"), "Copied 1 local upload"
    assert_equal "custom table", File.read(path(@linked, "aaaa"))
  end

  def test_handles_nil_service_configurations_without_error
    add_upload("aaaa", "unused")
    File.write(File.join(@linked, "config/storage.yml"), "# no services configured\n")
    output = run_ok(@linked, "setup")
    refute_includes output, "local upload"
    refute File.exist?(path(@linked, "aaaa"))
  end

  def test_nested_app_and_concurrent_setup_only_copy_once
    root = File.join(@linked, "apps/shop")
    write_app(root)
    configure(root)
    add_upload("aaaa", "nested", root: File.join(@main, "apps/shop"))
    outputs = 2.times.map { Thread.new { run_app(root, "setup") } }.map(&:value)
    outputs.each { |output, status| assert status.success?, output }
    assert_equal 1, outputs.count { |output, _| output.include?("Copied 1 local upload") }
    assert_equal "nested", File.read(path(root, "aaaa"))
    refute File.exist?(path(@linked, "aaaa"))
  end

  def test_streaming_fallback_and_custom_keys
    add_upload("album/photo", "cover")
    initializer(<<~'RUBY')
      require "railtree/upload_copier"
      class Railtree::UploadCopier
        def system(*) = false
      end
    RUBY
    run_ok(@linked, "setup")
    assert_equal "cover", File.read(path(@linked, "album/photo"))
    refute File.identical?(path(@linked, "album/photo"), path(@main, "album/photo"))
  end

  def test_refuses_invalid_upload_keys
    connection(@source) { |db| db.exec("INSERT INTO active_storage_blobs (key, service_name) VALUES ('../shared', 'local')") }
    assert_refused("Invalid local upload key")
  end

  def test_copy_error_and_interrupt_undo_only_new_files
    add_upload("aaaa", "existing")
    add_upload("bbbb", "first new")
    add_upload("cccc", "second new")
    FileUtils.mkdir_p(File.dirname(path(@linked, "aaaa")))
    File.write(path(@linked, "aaaa"), "existing")
    initializer(<<~'RUBY')
      require "railtree/upload_copier"
      class Railtree::UploadCopier
        alias real_copy_file copy_file
        def copy_file(source, staged)
          real_copy_file(source, staged)
          if source.end_with?("/cccc")
            raise Interrupt if ENV["INTERRUPT"]
            raise Errno::ENOSPC
          end
        end
      end
    RUBY
    [ nil, "1" ].each do |interrupt|
      output, status = run_app(@linked, "setup", env: { "INTERRUPT" => interrupt })
      refute status.success?, output
      assert_match(/No space|Interrupt|aborted/, output)
      assert_equal "existing", File.read(path(@linked, "aaaa"))
      assert_empty Dir.glob(File.join(@linked, "storage/**/.railtree-*"))
      assert_rolled_back
    end
  end

  def test_interrupt_during_publication_keeps_uploads_for_the_published_database
    add_upload("bbbb", "new file")
    initializer(<<~'RUBY')
      require "railtree/postgresql/client"
      module InterruptPublication
        def rename_database(...)
          super
          Thread.current.raise(Interrupt)
        end
      end
      Railtree::PostgreSQL::Client.prepend(InterruptPublication)
    RUBY
    output, status = run_app(@linked, "setup")
    refute status.success?, output
    assert_includes names, @target
    assert_equal "new file", File.read(path(@linked, "bbbb"))
    assert_empty names.grep(/\Arailtree_clone_/)
  end

  def test_failed_database_publication_removes_copied_files
    add_upload("bbbb", "new file")
    initializer(<<~'RUBY')
      require "railtree/postgresql/client"
      class Railtree::PostgreSQL::Client
        def rename_database(*)
          raise "failed after file copy" if Rails.root.join("storage/bb/bb/bbbb").file?
        end
      end
    RUBY
    out, status = run_app(@linked, "setup")
    refute status.success?, out
    assert_includes out, "failed after file copy"
    assert_rolled_back
  end

  def test_symlinks_and_external_roots_are_refused_unless_copying_is_disabled
    add_upload("aaaa", "main file")
    destination = File.join(@linked, "storage")
    File.symlink(File.join(@main, "storage"), destination)
    assert_refused("symlink")
    File.unlink(destination)
    file = path(@main, "aaaa")
    File.rename(file, "#{file}.saved")
    File.symlink("#{file}.saved", file)
    assert_refused("symlink")
    File.write(File.join(@linked, "config/storage.yml"), "local:\n  service: Disk\n  root: #{@directory}\n")
    assert_refused("disk root")
    configure(@linked, "copy_uploads" => false)
    run_ok(@linked, "setup")
    refute File.exist?(destination)
    assert_equal "main file", File.read(file)
  end

  private
    def configure(root, options = {})
      write_config(root, "name" => @app, "database" => { "strategy" => "clone", "clone" => options })
      app = File.join(root, "config/application.rb")
      return if File.read(app).include?('require "active_storage/engine"')
      File.write(app, File.read(app).sub('require "railtree"', <<~'RUBY'))
        require "active_job/railtie"
        require "active_storage/engine"
        require "railtree"
      RUBY
      File.write(File.join(root, "config/storage.yml"), <<~YAML)
        local:
          service: Disk
          root: <%= Rails.root.join("storage") %>
        covers:
          service: Disk
          root: <%= Rails.root.join("files/covers") %>
        remote:
          service: S3
      YAML
    end

    def initializer(code)
      FileUtils.mkdir_p(File.join(@linked, "config/initializers"))
      File.write(File.join(@linked, "config/initializers/test.rb"), code)
    end

    def path(root, key, service = "local")
      File.join(root, service == "local" ? "storage" : "files/covers", key[0, 2], key[2, 2], key)
    end

    def add_upload(key, contents, service: "local", root: @main)
      connection(@source) do |db|
        db.exec_params("INSERT INTO active_storage_blobs (key, service_name, byte_size, checksum) VALUES ($1, $2, $3, $4)",
          [ key, service, contents.bytesize, Digest::MD5.base64digest(contents) ])
      end
      file = path(root, key, service)
      FileUtils.mkdir_p(File.dirname(file))
      File.write(file, contents)
    end

    def assert_refused(message)
      out, status = run_app(@linked, "setup")
      refute status.success?, out
      assert_includes out, message
      refute_includes names, @target
    end

    def assert_rolled_back
      refute_includes names, @target
      assert_empty names.grep(/\Arailtree_clone_/)
      refute File.exist?(path(@linked, "bbbb"))
      refute File.exist?(path(@linked, "cccc"))
    end
end
