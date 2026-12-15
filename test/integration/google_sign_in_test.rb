require "test_helper"

class GoogleSignInTest < ActionDispatch::IntegrationTest
  test "a failed Google sign-in offers to register or try again later" do
    OmniAuth.config.test_mode = true
    OmniAuth.config.mock_auth[:google_oauth2] = :invalid_credentials

    get user_google_oauth2_omniauth_callback_path

    assert_redirected_to new_user_registration_url
    follow_redirect!
    assert_includes response.body, I18n.t("consents.oauth_sign_in_failed", provider: "Google")
  ensure
    OmniAuth.config.test_mode = false
    OmniAuth.config.mock_auth.delete(:google_oauth2)
  end

  test "an invited member is confirmed by Google sign-in" do
    OmniAuth.config.test_mode = true
    invited = User.find_or_invite!("invited@example.com")
    OmniAuth.config.mock_auth[:google_oauth2] = OmniAuth::AuthHash.new(
      provider: "google_oauth2", uid: "google-invited", info: { email: "invited@example.com", name: "Invited" }
    )

    get user_google_oauth2_omniauth_callback_path

    assert invited.reload.confirmed?
    assert_equal invited.id, controller.current_user&.id
  ensure
    OmniAuth.config.test_mode = false
    OmniAuth.config.mock_auth.delete(:google_oauth2)
  end

  test "a Google account without a verified email cannot sign in" do
    OmniAuth.config.test_mode = true
    OmniAuth.config.mock_auth[:google_oauth2] = OmniAuth::AuthHash.new(
      provider: "google_oauth2", uid: "google-noemail", info: { email: nil, name: "Nobody" }
    )

    assert_no_difference [ "User.count", "Identity.count" ] do
      get user_google_oauth2_omniauth_callback_path
    end

    assert_redirected_to new_user_session_url
    assert_equal I18n.t("devise.omniauth_callbacks.unverified_email", kind: "Google"), flash[:alert]
    assert_nil session[:pending_oauth_identity]
  ensure
    OmniAuth.config.test_mode = false
    OmniAuth.config.mock_auth.delete(:google_oauth2)
  end
end
