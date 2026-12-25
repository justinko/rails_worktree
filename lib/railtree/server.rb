require "socket"
require_relative "core"

module Railtree
  module Server
    def self.start(config, worktree, command)
      if config.portless?
        Portless.run(config.service_name(worktree), *command)
      else
        port = config.port(worktree)
        check_port(port)
        exec({ "PORT" => port.to_s }, *command)
      end
    end

    def self.check_port(port)
      [ "127.0.0.1", "::1" ].each do |address|
        begin
          TCPServer.new(address, port).close
        rescue Errno::EADDRNOTAVAIL, Errno::EAFNOSUPPORT
          next
        end
      end
    rescue Errno::EADDRINUSE, Errno::EACCES
      raise Error, "Port #{port} is unavailable. Set PORT to another port and retry bin/worktree."
    end
  end
end
