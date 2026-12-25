require "digest"
require "json"

module Railtree
  module PostgreSQL
    # Hash relative names and bytes so the same revision in two checkouts
    # shares a template. Include untracked seed inputs and deletions.
    class TemplateFingerprint
      CREATION_OPTIONS = %i[template encoding locale_provider locale collation ctype tablespace connection_limit].freeze

      def initialize(seeded_config, role, schema)
        @seeded = seeded_config
        @config = role.configuration_hash
        @schema = schema
      end

      def digest(postgres_version, artifacts:)
        hash = Digest::SHA256.new
        hash << JSON.generate([
          Rails.version,
          postgres_version,
          @seeded.seed_file,
          artifacts,
          @config.values_at(*CREATION_OPTIONS, :schema_search_path)
        ])
        files.each do |path|
          hash << path.relative_path_from(Rails.root).to_s << "\0" << Digest::SHA256.file(path).digest
        end
        hash.hexdigest
      end

      private
        def files
          inputs = [ @schema, "Gemfile.lock", "db/seeds", "db/seeds.rb" ]
          inputs << @seeded.seed_file if @seeded.custom_seed_file?
          inputs.concat(Array(@config[:migrations_paths] || ActiveRecord::Migrator.migrations_paths))
          (inputs + @seeded.dependencies).flat_map do |path|
            entry = Rails.root.join(path)
            if entry.directory?
              children = Dir.glob("**/*", File::FNM_DOTMATCH, base: entry)
              children.map { |item| entry.join(item) }.select(&:file?)
            elsif entry.file?
              [ entry ]
            elsif @seeded.dependencies.include?(path)
              raise Error, "Missing template dependency #{path}"
            else
              []
            end
          end.uniq.sort
        end
    end
  end
end
