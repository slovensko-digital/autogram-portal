# The email about the change of the terms and the price list (TermsChangeNotice), in one variant for users with a
# personal (Basic) organization and one for owners of PRO organizations. Each variant mentions only its own plan.
class TermsChangeMailer < ApplicationMailer
  TERMS_URL = "https://sluzby.slovensko.digital/autogram-portal/vseobecne-obchodne-podmienky/2027-01-01".freeze
  PRICE_LIST_URL = "https://sluzby.slovensko.digital/autogram-portal/cennik/2027-01-01".freeze
  CHANGES = {
    "basic" => %w[counting basic_limit test_environment],
    "pro" => %w[counting pro_price test_environment]
  }.freeze

  before_action do
    @user = params[:user]
    @variant = params[:variant].to_s
    raise ArgumentError, "unknown variant #{@variant.inspect}" unless CHANGES.key?(@variant)
  end
  before_action :set_locale

  default to: -> { @user.email }

  def notice
    @changes = CHANGES.fetch(@variant).map { |change| t("terms_change_mailer.notice.changes.#{change}") }
    mail(subject: t("terms_change_mailer.notice.subject"))
  end

  private

  def set_locale
    I18n.locale = @user.locale.presence || I18n.default_locale
  end
end
