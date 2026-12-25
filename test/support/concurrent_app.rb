require "socket"
require "timeout"

# One generated app, three processes, one browser profile and one disposable Redis.
module ConcurrentApp
  def test_concurrent_worktrees
    require "selenium-webdriver"
    # Other generated apps also use main_development with a different schema.
    postgres = PostgreSQL.start_cluster
    unless postgres && system("redis-server", "--version", out: File::NULL)
      ENV["CI"] ? flunk("Redis and PostgreSQL are required") : skip("Install Redis and PostgreSQL")
    end
    @servers = {}
    Dir.mktmpdir("rt-cache", "/tmp") do |dir|
      socket = File.join(dir, "redis.sock")
      redis = spawn("redis-server", "--port", "0", "--unixsocket", socket,
        "--save", "", "--appendonly", "no", chdir: dir, out: File::NULL)
      begin
        Timeout.timeout(10) { sleep 0.05 until File.socket?(socket) }
        generate("--database=postgresql", "--no-skip-active-job", "--no-skip-action-cable",
          connection: "host: #{postgres}\n  username: rw_test\n  port: 5432",
          install: ["--prune"])
        @env.merge!("CACHE_SOCKET" => socket, "REDIS_URL" => nil, "SECRET_KEY_BASE" => "shared" * 16)
        other = File.join(@directory, "second")
        git(@main, "worktree", "add", "--quiet", "--detach", other, "main")
        roots = [@main, @linked, other]
        urls = roots.map do |root|
          configure_services(root)
          run_ok(root, "bin/worktree", "setup")
          start_app(root)
        end
        checks = JSON.parse(run_ok(@linked, "bin/worktree", "doctor", "--json")).fetch("checks")
        %w[cache cable hostname development test].each do |name|
          assert checks.any? { |item| item["check"] == name && item["status"] == "pass" }, checks.inspect
        end
        options = Selenium::WebDriver::Chrome::Options.new
        options.add_argument("--headless")
        options.add_argument("--no-proxy-server")
        browser = Selenium::WebDriver.for(:chrome, options:)
        visit = lambda do |url, action|
          browser.navigate.to("#{url}/#{action}")
          browser.find_element(tag_name: "body").text
        end
        users = %w[jane alex sam]
        urls.each_with_index { |url, index| assert_equal "ok", visit.call(url, "login/#{users[index]}") }
        urls.reverse_each { |url| assert_equal "ok", visit.call(url, "work") }
        urls.each_with_index do |url, index|
          assert_equal ([users[index]] * 6).join("/"), visit.call(url, "state")
        end
        assert_equal "ok", visit.call(urls[1], "logout")
        assert_equal "/////", visit.call(urls[1], "state")
        stop_app(@servers.delete(@linked))
        run_ok(@linked, "bin/worktree", "reset")
        run_ok(@linked, "bin/worktree", "archive")
        [0, 2].each { |i| assert_equal ([users[i]] * 6).join("/"), visit.call(urls[i], "state") }
      ensure
        begin
          browser&.quit
        ensure
          @servers.each_value { |pid| stop_app(pid) }
          stop_app(redis)
        end
      end
    end
  end

  private
    def start_app(root)
      port = TCPServer.open("127.0.0.1", 0) { |s| s.local_address.ip_port.to_s }
      log = File.join(root, "server.log")
      pid = @servers[root] = spawn(@env.merge("PORT" => port), "bin/worktree", "server", chdir: root, out: log, err: [:child, :out])
      Timeout.timeout(45) do
        loop do
          TCPSocket.open("127.0.0.1", port.to_i, &:close)
          break
        rescue Errno::ECONNREFUSED
          flunk File.read(log) if Process.waitpid(pid, Process::WNOHANG)
          sleep 0.1
        end
      end
      host = root == @main ? "localhost" : "#{Railtree::GitWorktree.new(root).service_name("main")}.localhost"
      "http://#{host}:#{port}"
    end

    def stop_app(pid)
      Process.kill("TERM", pid)
      Timeout.timeout(10) { Process.wait(pid) }
    rescue Timeout::Error
      Process.kill("KILL", pid)
      Process.wait(pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end

    def configure_services(root)
      File.write(File.join(root, "db/schema.rb"), <<~SCHEMA)
        ActiveRecord::Schema[8.0].define do
          create_table(:visits) { |table| table.string :name }
        end
      SCHEMA
      path = File.join(root, "config/railtree.yml")
      config = YAML.safe_load_file(path)
      config["isolation"]["active_job"] = true
      config["server"]["command"] = %w[bin/rails server -b 127.0.0.1]
      File.write(path, config.to_yaml)
      File.write(File.join(root, "config/cable.yml"), <<~'YAML')
        development:
          adapter: redis
          path: <%= ENV.fetch("CACHE_SOCKET") %>
          channel_prefix: example
      YAML
      File.open(File.join(root, "config/environments/development.rb"), "a") do |file|
        file.puts <<~'APP'

          Rails.application.config.cache_store = :redis_cache_store, { path: ENV.fetch("CACHE_SOCKET"), namespace: "example" }
        APP
      end
      File.write(File.join(root, "config/routes.rb"), <<~'APP')
        Rails.application.routes.draw do
          get "login/:name", to: "probe#login"
          get "work", to: "probe#work"
          get "state", to: "probe#state"
          get "logout", to: "probe#logout"
        end
      APP
      File.write(File.join(root, "app/controllers/probe_controller.rb"), <<~'APP')
        require "redis"
        class ProbeController < ActionController::Base
          REDIS = Redis.new(path: ENV.fetch("CACHE_SOCKET"))
          INBOX = Queue.new

          class Visit < ActiveRecord::Base
          end

          class ListAdapter
            def enqueue(job)
              REDIS.rpush(job.queue_name, JSON.generate(job.serialize))
            end
            alias enqueue_at enqueue
          end

          class ExampleJob < ActiveJob::Base
            self.queue_adapter = ListAdapter.new
            queue_as :reports
            def perform(name)
              Rails.cache.write("worked", name)
            end
          end

          def login
            ready = Queue.new
            ActionCable.server.pubsub.subscribe("room", ->(data) { INBOX << data }, -> { ready << true })
            Timeout.timeout(10) { ready.pop }
            Visit.create!(id: 1, name: params[:name])
            cookies.signed[:session_id] = params[:name]
            session[:user] = params[:name]
            Rails.cache.write("name", params[:name])
            ExampleJob.perform_later(params[:name])
            render plain: "ok"
          end

          def work
            payload = REDIS.lpop(Railtree.queue_name(:reports))
            ActiveJob::Base.execute(JSON.parse(payload))
            ActionCable.server.pubsub.broadcast("room", session.fetch(:user))
            Rails.cache.write("broadcast", Timeout.timeout(10) { INBOX.pop })
            render plain: "ok"
          end

          def state
            render plain: [session[:user], cookies.signed[:session_id], Rails.cache.read("name"),
              Rails.cache.read("worked"), Rails.cache.read("broadcast"), Visit.find_by(id: 1)&.name].join("/")
          end

          def logout
            cookies.delete(:session_id)
            Visit.delete_all
            reset_session
            Rails.cache.clear
            render plain: "ok"
          end
        end
      APP
    end
end
