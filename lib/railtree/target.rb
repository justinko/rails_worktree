module Railtree
  # Cleanup can run in a different app process after the checkout has disappeared.
  # Derive this scope from the verified target, never from that process's Git path.
  Target = Data.define(:app, :identity, :environment) do
    def resource_namespace
      [ app, identity || "main", environment ].join("_")
    end
  end
end
