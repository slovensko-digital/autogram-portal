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

    return redirect_in_progress unless request_export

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

  # The new export, the expiry of the previous one and the job are saved together (GoodJob keeps its jobs in the
  # same database), so an error leaves no pending export without a job. The unique index allows one export in
  # progress per tenant; a double click that passed the check above fails here. The savepoint keeps a surrounding
  # transaction usable after the failed INSERT.
  def request_export
    TenantExport.transaction(requires_new: true) do
      export = @tenant.exports.create!(requested_by: current_user)
      @tenant.exports.ready.find_each(&:expire!)
      TenantExportJob.perform_later(export) or raise ActiveJob::EnqueueError, "TenantExportJob for export #{export.id} was not enqueued"
    end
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
