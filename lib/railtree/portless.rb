module Railtree
  class Portless
    class Error < Railtree::Error; end

    INSTALLATION = "Portless is enabled for this app. Install Node.js 24+ and run npm install -g portless."

    def self.url(name, environment: ENV)
      url = environment["PORTLESS_URL"]
      return url unless url.nil? || url.empty?

      output = IO.popen([ "portless", "get", name, "--no-worktree" ], &:read)
      raise Error, "Could not resolve the Portless URL for #{name}. Run portless doctor to check the proxy configuration." unless $?.success?

      output.strip
    rescue Errno::ENOENT
      raise Error, INSTALLATION
    end

    def self.run(name, *command, environment: {})
      exec environment, "portless", name, *command
    rescue Errno::ENOENT
      raise Error, INSTALLATION
    end
  end
end
