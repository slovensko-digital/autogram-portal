# The magic link from the email opens a confirmation page and only its form signs in, so mail scanners that open
# links do not use them up (a link works once, see SingleUseMagicLinkTokenizer).
class Users::MagicLinksController < Devise::MagicLinksController
  # Redeclaring a callback replaces Devise's (only: :show), so both actions are listed.
  prepend_before_action :allow_params_authentication!, only: :create
  prepend_before_action :require_no_authentication, only: [ :show, :create ]
  before_action :skip_authorization, only: [ :show, :create ]

  def show
    @token = link_params[:token].to_s
    @remember_me = link_params[:remember_me]
    @magic_link_user = resource_class.find_by_token_for(:magic_link, @token)
    if @magic_link_user
      # The URL carries a live token and the email: keep it from analytics and from the next page's referrer
      # (strict-origin, not no-referrer, which would send "Origin: null" and fail the form's CSRF origin check).
      @skip_analytics = true
      response.set_header("Referrer-Policy", "strict-origin")
      return
    end

    redirect_to new_session_path(resource_name), alert: t("devise.failure.magic_link_invalid")
  end

  # What Devise::MagicLinksController#show does: the strategy decodes (and uses up) the token.
  def create
    self.resource = warden.authenticate!(auth_options)
    set_flash_message!(:notice, :signed_in)
    sign_in(resource_name, resource)
    redirect_to after_sign_in_path_for(resource)
  end

  private

  def link_params
    link = params[resource_name]
    link.respond_to?(:key?) ? link : {}
  end
end
