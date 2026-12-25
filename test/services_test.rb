require "test_helper"
require "open3"

class ServicesTest < Minitest::Test
  include RepositoryFixture

  def test_namespaces_are_scoped_by_app_checkout_and_environment
    id = Railtree::GitWorktree.new(@linked).identity
    [ [@linked, "shop", "development", id], [@linked, "shop", "test", id],
      [@linked, "admin", "development", id], [@main, "shop", "development", "main"] ].each do |dir, name, env, tree|
      scope = "#{name}_#{tree}_#{env}"
      result = inspect_app(dir, name, env)
      assert_equal [scope, "#{scope}:tenant", "#{scope}.jobs.mail", "#{scope}.jobs.mail", "#{scope}:events"], result
    end
  end

  def test_initializer_queue_settings_keep_workers_and_producers_scoped
    [@main, @linked].each do |dir|
      FileUtils.mkdir_p(File.join(dir, "config/initializers"))
      FileUtils.mkdir_p(File.join(dir, "app/jobs"))
      File.write(File.join(dir, "config/initializers/queues.rb"), <<~RUBY)
        #{"ActiveJob::Base" if dir == @linked}
        Rails.application.config.active_job.queue_name_prefix = "reports"
        Rails.application.config.active_job.queue_name_delimiter = "-"
      RUBY
      File.write(File.join(dir, "app/jobs/eager_job.rb"), <<~RUBY)
        class EagerJob < ActiveJob::Base
          queue_as :mail
        end
      RUBY
      scope, _, queue, subscription, _, eager_queue = inspect_app(dir, "shop", "development", eager_load: true)
      assert_equal "#{scope}-reports-mail", queue
      assert_equal queue, subscription
      assert_equal queue, eager_queue
    end
  end

  def test_explicit_opt_out_only_affects_the_selected_service
    scope, cache, queue, subscription, cable = inspect_app(@linked, "shop", "development", { "active_job" => false })
    assert_equal "#{scope}:tenant", cache
    assert_equal "jobs.mail", queue
    assert_equal queue, subscription
    assert_equal "#{scope}:events", cable
  end

  def test_explicit_opt_out_and_production_preserve_application_settings
    disabled = { "cache" => false, "active_job" => false, "action_cable" => false }
    result = inspect_app(@linked, "shop", "development", disabled)
    assert_equal ["tenant", "jobs.mail", "jobs.mail", "events"], result.drop(1)
    result = inspect_app(@linked, "shop", "production")
    assert_equal [nil, "tenant", "jobs.mail", "jobs.mail", "events"], result
  end

  private
    def inspect_app(dir, name, env, isolation = nil, eager_load: false)
      FileUtils.mkdir_p(File.join(dir, "config"))
      settings = { "name" => name }
      settings["isolation"] = isolation if isolation
      File.write(File.join(dir, Railtree::Config::FILE), settings.to_yaml)
      File.write(File.join(dir, "config/cable.yml"), "#{env}:\n  adapter: redis\n  channel_prefix: events\n")
      script = <<~'APP'
        require "rails"
        require "active_job/railtie"
        require "action_cable/engine"
        require "railtree"
        class Shop < Rails::Application
          config.root = Dir.pwd
          config.eager_load = ENV["EAGER_LOAD"] == "1"
          config.logger = Logger.new(nil)
          config.cache_store = :redis_cache_store, { namespace: -> { "tenant" } }
          config.active_job.queue_name_delimiter = "."
          config.active_job.queue_name_prefix = "jobs"
        end
        Rails.application.initialize!
        unless Rails.application.config.active_job.queue_name_prefix == ActiveJob::Base.queue_name_prefix
          abort "Active Job and application configuration disagree"
        end
        class ExampleJob < ActiveJob::Base
          queue_as :mail
        end
        result = [Railtree.resource_namespace, Rails.cache.options.fetch(:namespace).call,
          ExampleJob.new.queue_name, Railtree.queue_name(:mail), ActionCable.server.config.cable[:channel_prefix]]
        result << EagerJob.new.queue_name if ENV["EAGER_LOAD"] == "1"
        puts JSON.generate(result)
      APP
      output, status = Open3.capture2e({ "RAILS_ENV" => env, "SECRET_KEY_BASE" => "example", "EAGER_LOAD" => (eager_load ? "1" : "0") },
        RbConfig.ruby, "-I", LIB, "-rbundler/setup", "-e", script, chdir: dir)
      assert status.success?, output
      JSON.parse(output.lines.last)
    end
end
