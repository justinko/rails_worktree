module Railtree
  # Internal environment variable protocol shared between bin/worktree and
  # child Rails processes.
  module Env
    SETUP = "RAILTREE_SETUP"
    MANAGEMENT = "RAILTREE_MANAGEMENT"
    DATABASE_STRATEGY = "RAILTREE_DATABASE_STRATEGY"
    RESET = "RAILTREE_RESET"
    SETUP_ID = "RAILTREE_SETUP_ID"
    RECLAIM = "RAILTREE_RECLAIM"
    INSPECT = "RAILTREE_INSPECT"

    module_function

    def rails_env(env = ENV)
      env.fetch("RAILS_ENV", env.fetch("RACK_ENV", "development"))
    end

    def managing?(env = ENV)
      env.key?(SETUP) || env.key?(MANAGEMENT)
    end

    def setup_for?(identity, env = ENV)
      !identity.nil? && env[SETUP] == identity
    end

    def strategy_override(identity, env = ENV)
      env[DATABASE_STRATEGY] if setup_for?(identity, env)
    end

    def inspecting?(env = ENV)
      env[INSPECT] == "1"
    end

    def reset?(env = ENV)
      env[RESET] == "1"
    end

    def consume_reclaim?(identity, env = ENV)
      !identity.nil? && env.delete(RECLAIM) == identity
    end

    def setup_id(env = ENV)
      env[SETUP_ID]
    end
  end
end
