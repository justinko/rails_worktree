require "socket"
require_relative "core"

module Railtree
  module Server
    def self.start(config, worktree, command, environment: ENV)
      ports = ports_for(config, worktree, environment:)
      ports.each { |key, port| check_port(port, key) }
      variables = ports.transform_values(&:to_s)
      if config.server.portless?
        Portless.run(config.service_name(worktree), *command, environment: variables, explicit: !config.server.service_name.nil?)
      else
        exec(variables, *command)
      end
    end

    def self.ports_for(config, worktree, environment: ENV)
      ports = {}
      ports["PORT"] = config.port(worktree, environment:) unless config.server.portless?
      config.service_ports(worktree, environment:).each do |service, port|
        key = Config::Server.port_env_key(service)
        if (other = ports.key(port))
          raise Error, "#{key} and #{other} both use port #{port}. Set #{key} to a different port."
        end
        ports[key] = port
      end
      ports
    end

    def self.check_port(port, key = "PORT")
      [ "127.0.0.1", "::1" ].each do |address|
        begin
          TCPServer.new(address, port).close
        rescue Errno::EADDRNOTAVAIL, Errno::EAFNOSUPPORT
          next
        end
      end
    rescue Errno::EADDRINUSE, Errno::EACCES
      raise Error, "Port #{port} is unavailable. Set #{key} to another port and retry bin/worktree."
    end
  end
end
