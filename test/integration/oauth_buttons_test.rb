require "test_helper"

class OauthButtonsTest < ActionDispatch::IntegrationTest
  test "the sign-in page offers Google and Microsoft" do
    get new_user_session_path

    assert_select "form[action=?]", user_google_oauth2_omniauth_authorize_path
    assert_select "form[action=?]", user_entra_id_omniauth_authorize_path
    assert_select "button", text: I18n.t("devise.shared.oauth_buttons.entra_id")
    assert_select "p", text: I18n.t("devise.shared.oauth_buttons.entra_id_hint")
  end

  test "the sign-up page offers Google and Microsoft" do
    get new_user_registration_path

    assert_select "form[action=?]", user_google_oauth2_omniauth_authorize_path
    assert_select "form[action=?]", user_entra_id_omniauth_authorize_path
    assert_select "button", text: I18n.t("devise.shared.oauth_buttons.entra_id")
  end

  test "the Microsoft button is hidden when Microsoft sign-in is not configured" do
    original = User.omniauth_providers
    User.omniauth_providers = [ :google_oauth2 ]

    get new_user_session_path

    assert_select "form[action=?]", user_entra_id_omniauth_authorize_path, count: 0
    assert_select "form[action=?]", user_google_oauth2_omniauth_authorize_path
  ensure
    User.omniauth_providers = original
  end
end
