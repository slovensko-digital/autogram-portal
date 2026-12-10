class Users::OmniauthController < Devise::OmniauthCallbacksController
  before_action :skip_authorization, only: [ :google_oauth2, :entra_id, :failure, :passthru ]

  def google_oauth2
    sign_in_with_provider
  end

  def entra_id
    sign_in_with_provider
  end

  def failure
    flash[:error] = t("consents.oauth_sign_in_failed", provider: Identity.provider_name(failed_strategy.name))
    redirect_to new_user_registration_url
  end

  private

  def sign_in_with_provider
    auth = request.env["omniauth.auth"]
    provider_name = Identity.provider_name(auth.provider)

    @user = User.find_or_link_from_provider_data(auth, locale: session[:locale])

    if @user.nil?
      verified_email = Identity.verified_email(auth)

      if verified_email.nil?
        flash[:alert] = t("devise.omniauth_callbacks.unverified_email", kind: provider_name)
        redirect_to new_user_session_url and return
      end

      unless StagingInstance.signup_allowed?(verified_email)
        flash[:alert] = t("devise.registrations.staging_signup_domain", addresses: StagingInstance.signup_allowed_addresses)
        redirect_to new_user_registration_url and return
      end

      session[:pending_oauth_identity] = {
        provider: auth.provider,
        uid:      auth.uid,
        email:    verified_email,
        name:     auth.info.name,
        locale:   session[:locale] || I18n.default_locale.to_s
      }
      redirect_to new_oauth_consent_url and return
    end

    unless @user.persisted?
      flash[:error] = t("consents.oauth_sign_in_failed", provider: provider_name)
      redirect_to new_user_registration_url and return
    end

    sign_in @user
    set_flash_message(:notice, :success, kind: provider_name) if is_navigational_format?

    # Users with several tenants are asked for consent after choosing one.
    if current_tenant&.basic? && !@user.accepted_current_policies?
      redirect_to new_consent_url
    else
      redirect_to after_sign_in_path_for(@user)
    end
  end
end
