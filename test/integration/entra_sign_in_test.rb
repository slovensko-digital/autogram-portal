require "test_helper"

class EntraSignInTest < ActionDispatch::IntegrationTest
  setup do
    OmniAuth.config.test_mode = true
    @user = users(:one)
    @user.update_columns(email: "one@example.com", confirmed_at: Time.current)
  end

  teardown do
    OmniAuth.config.test_mode = false
    OmniAuth.config.mock_auth.delete(:entra_id)
  end

  test "a linked Microsoft account signs in" do
    @user.identities.create!(provider: "entra_id", uid: "directory-1object-1")
    OmniAuth.config.mock_auth[:entra_id] = entra_auth(email: "someone.else@example.com", edov: false)

    get user_entra_id_omniauth_callback_path

    assert_redirected_to root_url
    assert_equal I18n.t("devise.omniauth_callbacks.success", kind: "Microsoft"), flash[:notice]
    assert_equal @user.id, controller.current_user&.id
  end

  test "the browser cannot choose the scope of the requested token" do
    OmniAuth.config.test_mode = false

    post user_entra_id_omniauth_authorize_path, params: { scope: "openid profile email api://attacker/.default" }

    assert_response :redirect
    assert_equal "openid profile email", Rack::Utils.parse_query(URI(response.location).query)["scope"]
  end

  test "an account is linked by email when the directory owns the domain" do
    OmniAuth.config.mock_auth[:entra_id] = entra_auth(email: "ONE@example.com")

    get user_entra_id_omniauth_callback_path

    assert_response :redirect
    assert @user.identities.exists?(provider: "entra_id")
    assert_equal @user.id, controller.current_user&.id
  end

  test "a Microsoft account without a verified domain is neither linked nor creates an account" do
    [ "one@example.com", "brand.new@example.com" ].each do |email|
      OmniAuth.config.mock_auth[:entra_id] = entra_auth(email: email, edov: false)

      assert_no_difference [ "User.count", "Identity.count" ] do
        get user_entra_id_omniauth_callback_path
      end

      assert_unverified_outcome
    end
  end

  test "a Microsoft account without an email cannot sign in" do
    OmniAuth.config.mock_auth[:entra_id] = entra_auth(email: nil)

    assert_no_difference [ "User.count", "Identity.count" ] do
      get user_entra_id_omniauth_callback_path
    end

    assert_unverified_outcome
  end

  test "a personal Microsoft account cannot sign in" do
    OmniAuth.config.mock_auth[:entra_id] = entra_auth(email: "brand.new@example.com", tid: OmniAuth::Strategies::EntraId::CONSUMERS_TENANT_GUID)

    assert_no_difference [ "User.count", "Identity.count" ] do
      get user_entra_id_omniauth_callback_path
    end

    assert_unverified_outcome
  end

  test "a new Microsoft user gets an account after consent" do
    OmniAuth.config.mock_auth[:entra_id] = entra_auth(email: "brand.new@example.com")

    get user_entra_id_omniauth_callback_path
    assert_redirected_to new_oauth_consent_url

    assert_difference "User.count", 1 do
      post oauth_consent_path, params: { agree_to_policies: "1" }
    end

    user = User.find_by!(email: "brand.new@example.com")
    assert user.confirmed?
    assert user.identities.exists?(provider: "entra_id")
    assert_equal I18n.t("devise.omniauth_callbacks.success", kind: "Microsoft"), flash[:notice]
  end

  test "an invited member is confirmed and signed in" do
    invited = User.find_or_invite!("invited@example.com")
    OmniAuth.config.mock_auth[:entra_id] = entra_auth(email: "invited@example.com")

    get user_entra_id_omniauth_callback_path

    assert invited.reload.confirmed?
    assert_equal invited.id, controller.current_user&.id
  end

  test "a failed Microsoft sign-in names Microsoft" do
    OmniAuth.config.mock_auth[:entra_id] = :invalid_credentials

    get user_entra_id_omniauth_callback_path

    assert_redirected_to new_user_registration_url
    follow_redirect!
    assert_includes response.body, I18n.t("consents.oauth_sign_in_failed", provider: "Microsoft")
  end

  private

  def assert_unverified_outcome
    assert_redirected_to new_user_session_url
    assert_equal I18n.t("devise.omniauth_callbacks.unverified_email", kind: "Microsoft"), flash[:alert]
    assert_nil session[:pending_oauth_identity]
  end

  def entra_auth(email:, uid: "directory-1object-1", edov: true, tid: "8d7c6b5a-1111-2222-3333-444455556666", name: "Jana Nová")
    OmniAuth::AuthHash.new(provider: "entra_id", uid: uid, info: { email: email, name: name },
                           extra: { raw_info: { "email" => email, "xms_edov" => edov, "tid" => tid } })
  end
end
