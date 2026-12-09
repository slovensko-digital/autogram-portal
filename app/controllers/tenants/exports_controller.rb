class Tenants::ExportsController < ApplicationController
  include ActiveStorage::SetCurrent

  DOWNLOAD_URL_EXPIRY = 5.minutes

  before_action :authenticate_user!
  before_action :set_tenant

  rescue_from Pundit::NotAuthorizedError, with: :render_owner_required

  def create
    authorize @tenant, :export?
    return redirect_in_progress if @tenant.exports.in_progress.exists?
    return redirect_to(tenant_settings_path, alert: t(".ready_exists")) if @tenant.exports.downloadable.exists?

    return redirect_in_progress unless request_export

    redirect_to tenant_settings_path, notice: t(".success")
  end

  def download
    authorize @tenant, :download_export?
    export = @tenant.exports.downloadable.find(params[:id])
    attachment = ActiveStorage::Attachment.where(record: export, name: %w[parts overview]).find(params[:attachment_id])
    ActivityEvent.record_export!(:tenant_export_downloaded, @tenant, byte_size: attachment.blob.byte_size)

    redirect_to attachment.blob.url(expires_in: DOWNLOAD_URL_EXPIRY, disposition: :attachment), allow_other_host: true
  end

  def destroy
    authorize @tenant, :destroy_export?
    export = @tenant.exports.ready.find(params[:id])
    TenantExport.transaction do
      export.expire!
      ActivityEvent.record_export!(:tenant_export_deleted, @tenant)
    end

    redirect_to tenant_settings_path, notice: t(".success")
  end

  private

  def set_tenant
    @tenant = current_tenant
  end

  # One transaction with a savepoint: GoodJob shares the database, so an error leaves no pending export without a job,
  # and a failed INSERT on the unique index leaves a surrounding transaction usable.
  def request_export
    TenantExport.transaction(requires_new: true) do
      export = @tenant.exports.create!(requested_by: current_user)
      @tenant.exports.ready.find_each(&:expire!)
      ActivityEvent.record_export!(:tenant_export_requested, @tenant, byte_size: @tenant.storage_bytes)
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
