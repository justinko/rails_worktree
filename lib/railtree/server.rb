require "socket"
require_relative "core"

module Railtree
  module Server
    def self.start(config, worktree, command)
      ports = ports_for(config, worktree)
      ports.each { |key, port| check_port(port, key) }
      environment = ports.transform_values(&:to_s)
      if config.portless?
        Portless.run(config.service_name(worktree), *command, environment:)
      else
        exec(environment, *command)
      end
    end

    def self.ports_for(config, worktree)
      ports = {}
      ports["PORT"] = config.port(worktree) unless config.portless?
      config.service_ports(worktree).each do |service, port|
        key = "#{service.upcase.tr("-", "_")}_PORT"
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
