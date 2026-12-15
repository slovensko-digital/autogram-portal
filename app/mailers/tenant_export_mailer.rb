class TenantExportMailer < ApplicationMailer
  helper TenantsHelper

  before_action do
    @export = params[:export]
    @user = @export.requested_by
    @tenant_name = @export.tenant.sender_display_name
    @url = edit_user_registration_url(anchor: "organization")
  end
  before_action :set_locale

  default to: -> { @user.email }

  def ready
    mail(subject: t(".subject")) if @user
  end

  def failed
    mail(subject: t(".subject")) if @user
  end

  private

  def set_locale
    I18n.locale = @user&.locale.presence || I18n.default_locale
  end
end
