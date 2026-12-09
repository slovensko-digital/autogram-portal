require_relative "boot"

require "rails/all"

# Require the gems listed in Gemfile, including any gems
# you've limited to :test, :development, or :production.
Bundler.require(*Rails.groups)

module AutogramPortal
  class Application < Rails::Application
    # Initialize configuration defaults for originally generated Rails version.
    config.load_defaults 8.0

    # Please, add to the `ignore` list any other `lib` subdirectories that do
    # not contain `.rb` files, or that should not be reloaded or eager loaded.
    # Common ones are `templates`, `generators`, or `middleware`, for example.
    config.autoload_lib(ignore: %w[assets tasks])

    config.active_storage.variant_processor = :disabled

    # Configuration for the application, engines, and railties goes here.
    #
    # These settings can be overridden in specific environments using the files
    # in config/environments, which are processed later.
    #
    # config.time_zone = "Central Time (US & Canada)"
    # config.eager_load_paths << Rails.root.join("extras")

    config.i18n.available_locales = [ :en, :sk ]
    config.i18n.default_locale = :sk

    # Controllers render their own denials; any denial they leave unhandled is a 403, not a 500.
    config.action_dispatch.rescue_responses["Pundit::NotAuthorizedError"] = :forbidden
    # Error pages are rendered by ErrorsController (translated, with a link back to the portal).
    config.exceptions_app = routes
    # A presigned S3 URL (the download of an export part) works for anyone who has it, so the log shows
    # "Redirected to [FILTERED]" instead.
    config.filter_redirect << /X-Amz-Signature/

    config.active_job.queue_adapter = :good_job
    config.good_job.enable_cron = true

    config.good_job.cron = {
      delete_old_eidentita_sessions: {
        cron: "every 2 hours",
        class: "Eidentita::SessionCleanupJob"
      },
      delete_old_anonymous_contracts: {
        cron: "every 5 minutes",
        class: "AnonymousContractsCleanupJob"
      },
      delete_expired_tenant_documents: {
        cron: "every day at 2am",
        class: "TenantRetentionJob"
      },
      contract_validation_records_maintenance: {
        cron: "every monday at 3am",
        class: "ContractValidationRecordsMaintenanceJob"
      },
      delete_expired_api_token_uses: {
        cron: "every hour",
        class: "ApiTokenUsesCleanupJob"
      },
      delete_expired_tenant_exports: {
        cron: "every hour",
        class: "TenantExportsCleanupJob"
      }
    }
  end
end
