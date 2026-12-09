# Deletes the files of expired exports and fails the exports in progress whose TenantExportJob is gone (discarded or
# deleted in the GoodJob dashboard, or never queued), so they do not block the next export forever.
class TenantExportsCleanupJob < ApplicationJob
  queue_as :default

  def perform
    each_export(TenantExport.due_for_expiry, &:expire!)
    each_export(TenantExport.in_progress) { |export| export.fail! unless export.job_unfinished? }
  end

  private

  # An export that cannot be cleaned up is reported and does not stop the others.
  def each_export(scope)
    scope.find_each do |export|
      yield export
    rescue StandardError => error
      Rails.error.report(error)
    end
  end
end
