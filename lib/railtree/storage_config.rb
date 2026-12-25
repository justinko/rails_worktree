module Railtree
  # Shared Active Storage configuration loader used by both UploadCopier and Doctor.
  module StorageConfig
    def self.load(allow_missing: false)
      configured = Rails.application.config.active_storage.service_configurations
      return configured if configured

      file = Rails.root.join("config/storage/#{Rails.env}.yml")
      file = Rails.root.join("config/storage.yml") unless file.exist?
      unless file.exist?
        return {} if allow_missing
        raise Error, "Missing Active Storage configuration in #{file}"
      end

      ActiveSupport::ConfigurationFile.parse(file) || {}
    end
  end
end
