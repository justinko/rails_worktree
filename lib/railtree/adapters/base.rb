module Railtree
  module Adapters
    # Base contract for database engine adapters supporting cleanup, cloning,
    # and seeded templates. Currently implemented for PostgreSQL.
    class Base
      attr_reader :config
      attr_accessor :server

      def initialize(config, server: nil)
        @config = config
        @server = server
      end

      def connect(_name)
        raise NotImplementedError
      end

      def with_primary_connection(_name)
        raise NotImplementedError
      end
    end
  end
end
