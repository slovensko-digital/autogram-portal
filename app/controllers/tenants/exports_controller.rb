# Lets an owner request the export of the organization's documents (packed by TenantExportJob) and download its
# files. A download redirects to a storage URL made at that moment and valid for minutes (a presigned S3 URL in
# production), never to a permanent link, so the parts do not go through Puma.
class Tenants::ExportsController < ApplicationController
  include ActiveStorage::SetCurrent # the Disk service builds its URLs from the request

  DOWNLOAD_URL_EXPIRY = 5.minutes

  before_action :authenticate_user!
  before_action :set_tenant

  rescue_from Pundit::NotAuthorizedError, with: :render_owner_required

  def create
    authorize @tenant, :export?
    return redirect_in_progress if @tenant.exports.in_progress.exists?

    export = create_pending_export
    return redirect_in_progress unless export

    @tenant.exports.ready.find_each(&:expire!)
    TenantExportJob.perform_later(export)
    redirect_to tenant_settings_path, notice: t(".success")
  end

  def download
    authorize @tenant, :download_export?
    export = @tenant.exports.downloadable.find(params[:id])
    attachment = ActiveStorage::Attachment.where(record: export, name: %w[parts overview]).find(params[:attachment_id])

    redirect_to attachment.blob.url(expires_in: DOWNLOAD_URL_EXPIRY, disposition: :attachment), allow_other_host: true
  end

  private

  def set_tenant
    @tenant = current_tenant
  end

  # The unique index allows one export in progress per tenant; a double click that passed the check above fails
  # here. The savepoint keeps a surrounding transaction usable after the failed INSERT.
  def create_pending_export
    TenantExport.transaction(requires_new: true) { @tenant.exports.create!(requested_by: current_user) }
  rescue ActiveRecord::RecordNotUnique
    nil
  end

  def redirect_in_progress
    redirect_to tenant_settings_path, alert: t("tenants.exports.create.in_progress")
  end

  def render_owner_required
    redirect_to tenant_settings_path, alert: t("tenants.alerts.owner_required")
  end
end
