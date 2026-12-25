module Railtree
  module PostgreSQL
    # Co-locates writing and verifying clone-preparation authorization metadata
    # on copied PostgreSQL primaries so before_database_drop cannot act on
    # unprepared copies that still reference external resources.
    module CopyGuard
      module_function

      # Bind preparation to this database and the schema lookup used by the
      # callback. A restored backup or a different search path needs review.
      def preparation_stamp(connection, target, oid)
        [ target, oid, connection.select_value("SELECT current_schemas(false)::text") ].join(":")
      end

      def mark_copy!(metadata, connection, target:, oid:, source:, primary:, seeded: false, app: Railtree.config.name)
        options = Rails.application.config.try(:railtree)
        prepare = options&.prepare_primary_clone
        if primary && prepare
          stamp = preparation_stamp(connection, target, oid)
          result = prepare.call(connection, Target.new(app, Railtree.identity, "development"))
          raise Error, "prepare_primary_clone failed" if result == false
          metadata[:railtree_prepared_primary] = stamp
        elsif seeded && options&.seeded_template_safe_to_copy == true
          metadata[:railtree_prepared_primary] = "seeded:#{source}:#{preparation_stamp(connection, target, oid)}"
        end
        metadata[:railtree_cloned_from] = source
      end

      # Check the authorization recorded on this copy, even if the checkout
      # has since switched strategies or the template has been removed.
      def prepared_primary?(metadata, connection, target:, oid:)
        source = metadata[:railtree_cloned_from]
        return false unless source

        options = Rails.application.config.railtree
        stamp = preparation_stamp(connection, target, oid)
        recorded = metadata[:railtree_prepared_primary]
        (options.prepare_primary_clone && recorded == stamp) ||
          (options.seeded_template_safe_to_copy == true && recorded == "seeded:#{source}:#{stamp}")
      end
    end
  end
end
