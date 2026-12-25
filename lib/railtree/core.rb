require "uri"
require_relative "version"

module Railtree
  class Error < StandardError; end

  ISOLATED_ENVIRONMENTS = %w[development test].freeze
end

require_relative "git_worktree"
require_relative "portless"
require_relative "config"
require_relative "target"
require_relative "state_store"
require_relative "database_urls"

module Railtree
  class << self
    def config
      @config ||= if Config.configured?(Rails.root)
        override = ENV["RAILTREE_DATABASE_STRATEGY"] if ENV["RAILTREE_SETUP"] && ENV["RAILTREE_SETUP"] == identity
        Config.load(Rails.root.to_s, strategy: override)
      else
        # Lets the app boot so the install generator can write the file.
        name = (Rails.application.class.module_parent_name || Rails.application.class.name).underscore
        Config.new(Rails.root.to_s, "name" => name)
      end
    end

    # The linked worktree for this checkout in development and test, otherwise nil.
    # Production never inspects Git.
    def current
      return @current if defined?(@current)

      @current = if ISOLATED_ENVIRONMENTS.include?(Rails.env)
        worktree = GitWorktree.new(Rails.root.to_s)
        worktree if worktree.linked?
      end
    end

    def linked?
      !current.nil?
    end

    def identity
      current&.identity
    end

    def database(environment, role = nil)
      config.database(environment, role, identity: (identity if ISOLATED_ENVIRONMENTS.include?(environment.to_s)))
    end

    # Appends the worktree identity to cookie names in linked development checkouts,
    # preserving Symbol vs String type.
    def suffixed(name)
      return name unless Rails.env.development? && current

      value = "#{name}_#{identity}"
      name.is_a?(Symbol) ? value.to_sym : value
    end

    # Appends the worktree identity in linked development and test checkouts for
    # external resources such as Redis keys, caches, and job queues.
    def namespace(key, separator: "_")
      return key unless current

      value = "#{key}#{separator}#{identity}"
      key.is_a?(Symbol) ? value.to_sym : value
    end

    # Per-app and per-environment scope, including main so that a cache clear
    # there cannot flush keys belonging to linked checkouts.
    def resource_namespace
      return unless ISOLATED_ENVIRONMENTS.include?(Rails.env) && Config.configured?(Rails.root)
      Target.new(config.name, identity, Rails.env).resource_namespace
    end

    # Use the same prefix and delimiter as the producer, including app settings.
    def queue_name(name)
      ActiveJob::Base.queue_name_from_part(name)
    end

    # Deterministic port for this checkout (or a named secondary service such as :vite).
    # Safe to call before Rails boots when requiring railtree/core or railtree/server.
    def port(service = nil, root: nil)
      if root.nil? && defined?(Rails) && Rails.respond_to?(:root) && Rails.root
        config.port(current || GitWorktree.new(Rails.root.to_s), service:)
      else
        dir = root || Dir.pwd
        Config.load(dir).port(GitWorktree.new(dir), service:)
      end
    end

    def service_name
      config.service_name(current || GitWorktree.new(Rails.root.to_s))
    end

    def app_url
      @app_url ||= URI.parse(config.url(current || GitWorktree.new(Rails.root.to_s)))
    end

    def url_options
      { host: app_url.host, protocol: app_url.scheme, port: app_url.port }
    end

    def reset!
      remove_instance_variable(:@current) if defined?(@current)
      @config = @app_url = nil
    end
  end
end
