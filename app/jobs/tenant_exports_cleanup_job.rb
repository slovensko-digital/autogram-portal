class TenantExportsCleanupJob < ApplicationJob
  queue_as :default

  def perform
    TenantExport.due_for_expiry.find_each(&:expire!)
  end
end
