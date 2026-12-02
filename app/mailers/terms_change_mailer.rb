# The email about the change of the terms and the price list (TermsChangeNotice), in one variant for users with a
# personal (Basic) organization and one for owners of PRO organizations. Each variant mentions only its own plan.
class TermsChangeMailer < ApplicationMailer
  TERMS_URL = "https://sluzby.slovensko.digital/autogram-portal/vseobecne-obchodne-podmienky/2027-01-01".freeze
  PRICE_LIST_URL = "https://sluzby.slovensko.digital/autogram-portal/cennik/2027-01-01".freeze
  # The notice goes to everyone at once, so an SMTP server that turns mail away for a while (busy, over its
  # sending limit, unreachable) gets it again later, over a few hours, instead of the notice being lost.
  class DeliveryJob < ActionMailer::MailDeliveryJob
    retry_on Net::SMTPServerBusy, Net::OpenTimeout, Net::ReadTimeout, Errno::ECONNREFUSED, Errno::ECONNRESET,
      wait: :polynomially_longer, attempts: 10
  end
  self.delivery_job = DeliveryJob

  VARIANTS = %w[basic pro].freeze
  CHANGES = %w[counting test_environment].freeze

  before_action do
    @user = params[:user]
    @variant = params[:variant].to_s
    raise ArgumentError, "unknown variant #{@variant.inspect}" unless VARIANTS.include?(@variant)
  end
  before_action :set_locale

  default to: -> { @user.email }

  def notice
    @changes = CHANGES.map { |change| t("terms_change_mailer.notice.changes.#{change}") }
    mail(subject: t("terms_change_mailer.notice.subject"))
  end

  private

  def set_locale
    I18n.locale = @user.locale.presence || I18n.default_locale
  end
end
