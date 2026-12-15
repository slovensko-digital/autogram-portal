require "test_helper"

class DocsControllerTest < ActionDispatch::IntegrationTest
  test "federation documentation is shown only when the federation base URL is configured" do
    with_federation_base_url(nil) do
      get docs_path
      assert_response :success
      assert_select "section#federation", count: 0
      assert_select "a[href='#federation']", count: 0
    end

    with_federation_base_url("https://portal.example.com") do
      get docs_path
      assert_response :success
      assert_select "section#federation", count: 1
      assert_select "a[href='#federation']", count: 1
    end
  end

  test "the guide explains signing on paper to the signer and the sender" do
    get docs_path

    assert_select "section#signing h3#allowed-methods", text: I18n.t("docs.index.signing.allowed_methods_title")
    assert_select "section#signing dt", text: I18n.t("docs.index.signing.allowed_methods.scan.label")
    assert_select "section#signing #paper-signing h3", text: I18n.t("docs.index.signing.paper_title")
    assert_select "section#signing #paper-signing ol li", count: 4
    assert_select "section#signing #paper-signing h4", text: I18n.t("docs.index.signing.paper_review_title")
    assert_select "section#bundles dt", text: I18n.t("helpers.recipients.status.awaiting_review"), count: 2, message: "a bundle state and a recipient state"
    assert_select "section#received dt", text: I18n.t("bundles.received.state_awaiting_review")
    assert_select "section#dashboard li strong", text: I18n.t("docs.index.dashboard.sections.awaiting_review.label")
  end

  test "guide describes the export of organization documents" do
    get docs_path
    assert_response :success
    assert_includes response.body, I18n.t("docs.index.account.organization_items.export.label")
    assert_includes response.body, ERB::Util.html_escape(I18n.t("docs.index.account.organization_items.export.description"))
    assert_includes I18n.t("docs.index.account.organization_items.export.description"), "PRO"
    assert_includes I18n.t("docs.index.account.organization_items.export.description"), "2"
  end

  test "the guide describes Microsoft sign-in" do
    get docs_path
    assert_response :success
    assert_includes response.body, I18n.t("docs.index.organizations.sign_in.microsoft.label")
  end

  test "the guide leaves out Microsoft sign-in when it is not configured" do
    original = User.omniauth_providers
    User.omniauth_providers = [ :google_oauth2 ]
    get docs_path
    assert_response :success
    assert_not_includes response.body, I18n.t("docs.index.organizations.sign_in.microsoft.label")
  ensure
    User.omniauth_providers = original
  end

  test "the guide no longer mentions remember me" do
    get docs_path
    assert_response :success
    assert_not_includes response.body, "Zapamätať si ma"
    assert_no_match(/remember me/i, I18n.t("docs.index.organizations.sign_in.magic_link.description", locale: :en))
  end

  private

  def with_federation_base_url(value)
    original = ENV["FEDERATION_BASE_URL"]
    value.nil? ? ENV.delete("FEDERATION_BASE_URL") : ENV["FEDERATION_BASE_URL"] = value
    yield
  ensure
    original.nil? ? ENV.delete("FEDERATION_BASE_URL") : ENV["FEDERATION_BASE_URL"] = original
  end
end
