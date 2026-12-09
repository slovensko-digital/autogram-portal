# Packs the documents of a TenantExport into ZIP parts and e-mails the owner who requested it. A worker that was
# interrupted (deploy, restart) is retried and TenantExportPacker resumes through its cursor.
class TenantExportJob < ApplicationJob
  include GoodJob::ActiveJobExtensions::Concurrency
  include GoodJob::ActiveJobExtensions::InterruptErrors

  queue_as :default

  good_job_concurrency_rule label: "tenant_export", apply_label: true, perform_limit: 1
  retry_on GoodJob::InterruptError, wait: 0, attempts: 10

  def perform(export)
    return unless export.pending? || export.processing?

    begin
      export.update!(status: :processing, started_at: export.started_at || Time.current)
      pack(export)
      finished_at = Time.current
      export.update!(status: :ready, finished_at: finished_at, expires_at: finished_at + TenantExport::RETENTION)
    rescue StandardError => error
      Rails.error.report(error)
      fail_export(export)
      return
    end

    notify(export, :ready)
  end

  private

  def pack(export)
    TenantExportPacker.new(export).call
  end

  def fail_export(export)
    export.parts.purge
    export.overview.purge
    export.update!(status: :failed)
    notify(export, :failed)
  end

  def notify(export, mail)
    TenantExportMailer.with(export: export).public_send(mail).deliver_later if export.requested_by
  rescue StandardError => error
    Rails.error.report(error) # the export itself is done, so a mail problem must not undo it
  end
end
