# Preview all emails at http://localhost:3000/rails/mailers/tenant_export_mailer
class TenantExportMailerPreview < ActionMailer::Preview
  def ready
    TenantExportMailer.with(export: export(status: :ready, expires_at: TenantExport::RETENTION.from_now)).ready
  end

  def failed
    TenantExportMailer.with(export: export(status: :failed)).failed
  end

  private

  def export(**attributes)
    TenantExport.new(tenant: Tenant.first, requested_by: User.first, **attributes)
  end
end
