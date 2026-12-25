require "digest"
require "json"

module Railtree
  # Hash relative names and bytes so the same revision in two checkouts
  # shares a template. Include untracked seed inputs and deletions.
  class TemplateFingerprint
    CREATION_OPTIONS = %i[template encoding locale_provider locale collation ctype tablespace connection_limit].freeze

    def initialize(settings, role, schema)
      @settings = settings
      @config = role.configuration_hash
      @schema = schema
    end

    def digest(postgres_version, artifacts:)
      hash = Digest::SHA256.new
      hash << JSON.generate([
        Rails.version,
        postgres_version,
        @settings.template_seed_file,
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
        inputs << @settings.template_seed_file if @settings.custom_template_seed_file?
        inputs.concat(Array(@config[:migrations_paths] || ActiveRecord::Migrator.migrations_paths))
        (inputs + @settings.seed_dependencies).flat_map do |path|
          entry = Rails.root.join(path)
          if entry.directory?
            children = Dir.glob("**/*", File::FNM_DOTMATCH, base: entry)
            children.map { |item| entry.join(item) }.select(&:file?)
          elsif entry.file?
            [ entry ]
          elsif @settings.seed_dependencies.include?(path)
            raise Error, "Missing template dependency #{path}"
          else
            []
          end
        end.uniq.sort
      end
  end
end
