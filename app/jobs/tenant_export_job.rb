# Packs the documents of a TenantExport into ZIP parts and e-mails the owner who requested it. A worker that was
# interrupted (deploy, restart) is retried and TenantExportPacker resumes through its cursor.
class TenantExportJob < ApplicationJob
  include GoodJob::ActiveJobExtensions::Concurrency
  include GoodJob::ActiveJobExtensions::InterruptErrors

  queue_as :default

  good_job_concurrency_rule label: "tenant_export", apply_label: true, perform_limit: 1
  retry_on GoodJob::InterruptError, wait: 0, attempts: 10

  # A job that ends without finishing its export (the retries after interrupted workers ran out, or an error escaped
  # perform) fails the export, so it does not block the next one. Jobs discarded or deleted in the GoodJob dashboard
  # never get here; TenantExportsCleanupJob fails their exports.
  after_discard do |job|
    export = job.arguments.first
    export = TenantExport.find_by(id: export.id) if export.is_a?(TenantExport)
    export.fail! if export&.in_progress?
  end

  def perform(export)
    return unless export.in_progress?

    begin
      export.update!(status: :processing, started_at: export.started_at || Time.current)
      pack(export)
      finished_at = Time.current
      export.update!(status: :ready, finished_at: finished_at, expires_at: finished_at + TenantExport::RETENTION)
    rescue StandardError => error
      Rails.error.report(error)
      export.fail!
      return
    end

    export.notify_requester(:ready)
  end

  private

  def pack(export)
    TenantExportPacker.new(export).call
  end
end
