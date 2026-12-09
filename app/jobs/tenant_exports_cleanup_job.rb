class TenantExportsCleanupJob < ApplicationJob
  queue_as :default

  def perform
    each_export(TenantExport.due_for_expiry, &:expire!)
    each_export(TenantExport.in_progress) { |export| export.fail! unless export.job_unfinished? }
  end

  private

  def each_export(scope)
    scope.find_each do |export|
      yield export
    rescue StandardError => error
      Rails.error.report(error)
    end
  end
end
