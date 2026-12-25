require "test_helper"
require "open3"
require "pathname"
require "railtree/doctor"

class DoctorTest < Minitest::Test
  def test_local_path_accepts_symlinked_rails_root_ancestor_and_rejects_internal_symlinks
    Dir.mktmpdir("railtree-doctor") do |dir|
      real_root = File.join(File.realpath(dir), "real-app")
      symlink_parent = File.join(dir, "alias")
      FileUtils.mkdir_p(File.join(real_root, "storage"))
      FileUtils.mkdir_p(File.join(real_root, "outside"))
      File.symlink(File.dirname(real_root), symlink_parent)
      File.symlink(File.join(real_root, "outside"), File.join(real_root, "linked_storage"))

      aliased_root = File.join(symlink_parent, "real-app")
      script = <<~RUBY
        $LOAD_PATH.unshift #{LIB.inspect}
        require "pathname"
        require "railtree/doctor"
        module Rails
          def self.root = Pathname(#{aliased_root.inspect})
        end
        doctor = Railtree::Doctor.new(Rails.root.to_s)
        results = [
          doctor.send(:local_path?, "storage"),
          doctor.send(:local_path?, Rails.root.join("storage")),
          doctor.send(:local_path?, File.join(#{real_root.inspect}, "storage")),
          doctor.send(:local_path?, "linked_storage"),
          doctor.send(:local_path?, "../outside"),
          doctor.send(:local_path?, "")
        ]
        puts JSON.generate(results)
      RUBY

      output, status = Open3.capture2e(RbConfig.ruby, "-rjson", "-e", script)
      assert status.success?, output
      assert_equal [ true, true, true, false, false, false ], JSON.parse(output.lines.last)
    end
  end
end
