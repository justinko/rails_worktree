require "json"

module Railtree
  module PostgreSQL
    # Reads and writes verified JSON metadata stored in PostgreSQL database
    # comments for sealed seeded template slots.
    class TemplateCatalog
      SCHEMA_VERSION = 1

      def initialize(client, artifacts:)
        @client = client
        @artifacts = !!artifacts
      end

      def write(connection, database_name, slot:, oid:, used:, created:, digest:)
        payload = JSON.generate({
          "railtree_template" => SCHEMA_VERSION,
          "server" => @client.server,
          "slot" => slot,
          "oid" => oid,
          "used" => used,
          "artifacts" => @artifacts,
          "created" => created,
          "digest" => digest
        })
        connection.execute("COMMENT ON DATABASE #{connection.quote_table_name(database_name)} IS #{connection.quote(payload)}")
      end

      def read(connection, name, slot: name)
        row = @client.database(connection, name)
        return nil unless row
        oid = row.fetch("oid")
        raw = connection.select_value(<<~SQL)
          SELECT shobj_description(oid, 'pg_database') FROM pg_database
          WHERE oid = #{connection.quote(oid)} AND datname = #{connection.quote(name)} AND NOT datallowconn AND NOT datistemplate
        SQL
        parsed = parse(raw)
        valid = parsed &&
          parsed["railtree_template"] == SCHEMA_VERSION &&
          parsed["server"] == @client.server &&
          parsed["slot"] == slot &&
          parsed["oid"] == oid &&
          parsed["used"].is_a?(Integer) && parsed["used"].positive? &&
          (parsed["artifacts"] == true || parsed["artifacts"] == false) &&
          parsed["created"].is_a?(Integer) && parsed["created"] >= 0 &&
          parsed["digest"].is_a?(String) && /\A[0-9a-f]{64}\z/.match?(parsed["digest"]) &&
          row["sessions"].zero?
        raise Error, "Refusing unverified template #{name}" unless valid

        {
          name: slot,
          oid:,
          files: parsed["artifacts"],
          used: parsed["used"],
          created: parsed["created"],
          digest: parsed["digest"]
        }
      end

      private
        def parse(raw)
          return nil unless raw.is_a?(String)
          data = JSON.parse(raw)
          data if data.is_a?(Hash)
        rescue JSON::ParserError
          nil
        end
    end
  end
end
