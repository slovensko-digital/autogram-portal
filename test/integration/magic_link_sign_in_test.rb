require "test_helper"

class MagicLinkSignInTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @user = users(:one)
    @user.update_columns(email: "magic@example.com", confirmed_at: Time.current)
  end

  test "opening the link twice does not sign in or use it up" do
    token = @user.encode_passwordless_token

    2.times do
      get user_magic_link_path(link_params(token))

      assert_response :success
      assert_includes response.body, @user.email
      assert_select "form[action=?][method=post]", user_magic_link_path do
        assert_select "input[type=hidden][name=?][value=?]", "user[token]", token
        assert_select "input[type=hidden][name=?][value=?]", "user[remember_me]", "1"
      end
    end
    assert_nil @user.reload.magic_link_used_at

    get dashboard_path
    assert_redirected_to new_user_session_path

    post user_magic_link_path, params: link_params(token)
    assert_response :redirect
    assert_equal @user, request.env["warden"].user(:user)
  end

  test "the page keeps the link away from analytics and the next page's referrer" do
    original = ENV["PLAUSIBLE_SCRIPT_URL"]
    ENV["PLAUSIBLE_SCRIPT_URL"] = "https://analytics.example.com/script.js"

    get new_user_session_path
    assert_select "script[src=?]", "https://analytics.example.com/script.js"

    get user_magic_link_path(link_params(@user.encode_passwordless_token))

    assert_response :success
    assert_select "script[src=?]", "https://analytics.example.com/script.js", count: 0
    assert_equal "strict-origin", response.headers["Referrer-Policy"]
  ensure
    ENV["PLAUSIBLE_SCRIPT_URL"] = original
  end

  test "a link signs in only once" do
    token = @user.encode_passwordless_token

    post user_magic_link_path, params: link_params(token)
    assert_equal @user, request.env["warden"].user(:user)
    delete destroy_user_session_path

    post user_magic_link_path, params: link_params(token)

    assert_nil request.env["warden"].user(:user)
    assert_equal I18n.t("devise.failure.magic_link_invalid"), flash[:alert]
  end

  test "HEAD does not use the link" do
    token = @user.encode_passwordless_token

    head user_magic_link_path(link_params(token))

    assert_nil @user.reload.magic_link_used_at
    post user_magic_link_path, params: link_params(token)
    assert_equal @user, request.env["warden"].user(:user)
  end

  test "old, tampered and missing tokens go back to sign-in" do
    token = @user.encode_passwordless_token

    [ @user.to_sgid(for: "login").to_s, "#{token}x", nil ].each do |bad_token|
      get user_magic_link_path(user: { email: @user.email, token: bad_token }.compact)

      assert_redirected_to new_user_session_path
      assert_equal I18n.t("devise.failure.magic_link_invalid"), flash[:alert]
    end
    assert_nil @user.reload.magic_link_used_at
  end

  test "expired link goes back to sign-in" do
    token = @user.encode_passwordless_token

    travel 21.minutes do
      get user_magic_link_path(link_params(token))
    end

    assert_redirected_to new_user_session_path
    assert_equal I18n.t("devise.failure.magic_link_invalid"), flash[:alert]
  end

  test "signed-in user opening a link is redirected and the link stays unused" do
    token = @user.encode_passwordless_token
    sign_in @user

    get user_magic_link_path(link_params(token))
    assert_response :redirect
    post user_magic_link_path, params: link_params(token)
    assert_response :redirect

    assert_nil @user.reload.magic_link_used_at
  end

  test "magic link with remember me signs in and sets the remember cookie" do
    post user_magic_link_path, params: link_params(@user.encode_passwordless_token)

    assert_response :redirect
    assert cookies["remember_user_token"].present?
    assert @user.reload.remember_token.present?

    get dashboard_path
    assert_response :success
  end

  test "signing out forgets the remember token" do
    post user_magic_link_path, params: link_params(@user.encode_passwordless_token)

    delete destroy_user_session_path

    assert_nil @user.reload.remember_token
  end

  private

  def link_params(token, remember_me: "1")
    { user: { email: @user.email, token: token, remember_me: remember_me } }
  end
end
