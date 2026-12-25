module Railtree
  # Cleanup can run in a different app process after the checkout has disappeared.
  # Derive this scope from the verified target, never from that process's Git path.
  Target = Data.define(:app, :identity, :environment) do
    def resource_namespace
      [app, identity || "main", environment].join("_")
    end

    def self.provision!
      DatabaseUrls.require_isolation!
      unless Rails.env.development? && Railtree.current && Railtree.config.provision?
        raise Error, "Provisioning requires a linked development checkout with setup.provision enabled"
      end
      callback = Rails.application.config.railtree.after_setup
      raise Error, "Configure config.railtree.after_setup or disable setup.provision" unless callback
      target = new(Railtree.config.name, Railtree.identity, "development")
      raise Error, "after_setup failed" if callback.call(target) == false
    end
  end
end
