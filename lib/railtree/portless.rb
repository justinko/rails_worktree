module Railtree
  class Portless
    class Error < Railtree::Error; end

    INSTALLATION = "Portless is enabled for this app. Install Node.js 24+ and run npm install -g portless."

    # Normalize before adding the checkout prefix.
    def self.normalize_service_name(value)
      raise Error, "server.service_name must be a string" unless value.is_a?(String)

      name = value.strip.sub(%r{\Ahttps?://}i, "").partition("/").first.downcase.delete_suffix(".localhost")
      unless name.match?(/\A[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?\z/) && !name.include?("..")
        raise Error, "server.service_name must be a Portless hostname using letters, digits, hyphens and dots"
      end
      # Portless can shorten long labels at startup but reject them during lookup.
      if name.split(".").any? { |label| label.length > 63 }
        raise Error, "Each label in server.service_name must be at most 63 characters"
      end
      name
    end

    def self.url(name, environment: ENV)
      url = environment["PORTLESS_URL"]
      return url unless url.nil? || url.empty?

      output = IO.popen([ "portless", "get", name, "--no-worktree" ], &:read)
      raise Error, "Could not resolve the Portless URL for #{name}. Run portless doctor to check the proxy configuration." unless $?.success?

      output.strip
    rescue Errno::ENOENT
      raise Error, INSTALLATION
    end

    def self.run(name, *command, environment: {}, explicit: false)
      # An explicit name can also be a Portless command, such as "run".
      args = explicit ? [ "--name", name ] : [ name ]
      exec environment, "portless", *args, *command
    rescue Errno::ENOENT
      raise Error, INSTALLATION
    end
  end
end
