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

  def test_portless_service_name_does_not_change_cache_queue_or_cable_namespaces
    original = inspect_app(@linked, "shop", "development")
    assert_equal original, inspect_app(@linked, "shop", "development", service_name: "123app")
  end

  def test_initializer_queue_settings_keep_workers_and_producers_scoped
    [@main, @linked].each do |dir|
      FileUtils.mkdir_p(File.join(dir, "config/initializers"))
      FileUtils.mkdir_p(File.join(dir, "app/jobs"))
      File.write(File.join(dir, "config/initializers/queues.rb"), <<~RUBY)
        if defined?(EarlyJobs)
          class InitializerJob < ActiveJob::Base
            queue_as :mail
          end
        end
        Rails.application.config.active_job.queue_name_prefix = "reports"
        Rails.application.config.active_job.queue_name_delimiter = "-"
      RUBY
      File.write(File.join(dir, "app/jobs/eager_job.rb"), <<~RUBY)
        class EagerJob < ActiveJob::Base
          queue_as :mail
        end
      RUBY
      result = inspect_app(dir, "shop", "development", eager_load: true, early_jobs: dir == @linked)
      scope, _, queue, subscription, _, eager_queue, early, dynamic, initializer = result
      assert_equal "#{scope}-reports-mail", queue
      assert_equal queue, subscription
      assert_equal queue, eager_queue
      if dir == @linked
        assert_equal queue, early
        assert_equal queue, initializer
        assert_equal queue, dynamic
      end
    end
  end

  def test_jobs_defined_by_an_earlier_railtie_use_the_worker_queue
    scope, _, _, subscription, _, early, dynamic = inspect_app(@main, "shop", "development", early_jobs: true)
    assert_equal "#{scope}.jobs.mail", subscription
    assert_equal subscription, early
    assert_equal subscription, dynamic
  end

  def test_implicit_redis_adapter_is_scoped_and_recognized_by_doctor
    scope, _, _, _, prefix, check = inspect_app(@linked, "shop", "test", implicit_redis: true)
    assert_equal "#{scope}:events", prefix
    assert_equal "pass", check.fetch("status")
    assert_equal "Scoped Redis channels", check.fetch("message")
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
    def inspect_app(dir, name, env, isolation = nil, eager_load: false, early_jobs: false, implicit_redis: false, service_name: nil)
      FileUtils.mkdir_p(File.join(dir, "config"))
      settings = { "name" => name }
      settings["server"] = { "portless" => true, "service_name" => service_name } if service_name
      settings["isolation"] = isolation if isolation
      File.write(File.join(dir, Railtree::Config::FILE), settings.to_yaml)
      adapter = implicit_redis ? "url: redis://localhost:6379" : "adapter: redis"
      File.write(File.join(dir, "config/cable.yml"), "#{env}:\n  #{adapter}\n  channel_prefix: events\n")
      script = <<~'APP'
        require "rails"
        require "active_job/railtie"
        require "action_cable/engine"
        if ENV["EARLY_JOBS"] == "1"
          class EarlyJobs < Rails::Railtie
            initializer "early.jobs", before: "railtree.jobs" do
              class EarlyJob < ActiveJob::Base
                queue_as :mail
              end
              class DynamicJob < ActiveJob::Base
                queue_as { arguments.first }
              end
            end
          end
        end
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
        if defined?(EarlyJobs)
          result.push(EarlyJobs::EarlyJob.new.queue_name, EarlyJobs::DynamicJob.new(:mail).queue_name)
          result << InitializerJob.new.queue_name if defined?(InitializerJob)
        end
        unless ActionCable.server.config.cable.key?(:adapter)
          require "railtree/doctor"
          result << Railtree::Doctor.runtime.find { |item| item["check"] == "cable" }
        end
        puts JSON.generate(result)
      APP
      output, status = Open3.capture2e({ "RAILS_ENV" => env, "SECRET_KEY_BASE" => "example",
        "PORTLESS_URL" => ("https://#{service_name}.localhost" if service_name),
        "EAGER_LOAD" => (eager_load ? "1" : "0"), "EARLY_JOBS" => (early_jobs ? "1" : "0") },
        RbConfig.ruby, "-I", LIB, "-rbundler/setup", "-e", script, chdir: dir)
      assert status.success?, output
      JSON.parse(output.lines.last)
    end
end
