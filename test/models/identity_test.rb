# == Schema Information
#
# Table name: identities
#
#  id         :bigint           not null, primary key
#  provider   :string           not null
#  uid        :string           not null
#  created_at :datetime         not null
#  updated_at :datetime         not null
#  user_id    :bigint           not null
#
# Indexes
#
#  index_identities_on_provider_and_uid      (provider,uid) UNIQUE
#  index_identities_on_user_id               (user_id)
#  index_identities_on_user_id_and_provider  (user_id,provider) UNIQUE
#
# Foreign Keys
#
#  fk_rails_...  (user_id => users.id)
#
require "test_helper"

class IdentityTest < ActiveSupport::TestCase
  test "names providers for people" do
    assert_equal "Microsoft", Identity.provider_name("entra_id")
    assert_equal "Google", Identity.provider_name(:google_oauth2)
  end

  def auth(provider:, email: "a@example.com", raw_info: {})
    OmniAuth::AuthHash.new(provider: provider, uid: "u", info: { email: email }, extra: { raw_info: raw_info })
  end

  test "Google vouches for the email it returns" do
    assert_equal "a@example.com", Identity.verified_email(auth(provider: "google_oauth2"))
    assert_nil Identity.verified_email(auth(provider: "google_oauth2", email: nil))
  end

  test "Entra vouches for the email only when the directory owns its domain" do
    [ true, "true" ].each do |value|
      assert_equal "a@example.com", Identity.verified_email(auth(provider: "entra_id", raw_info: { "xms_edov" => value }))
    end
    [ false, "false", nil ].each do |value|
      assert_nil Identity.verified_email(auth(provider: "entra_id", raw_info: { "xms_edov" => value }))
    end
    assert_nil Identity.verified_email(auth(provider: "entra_id"))
  end

  test "Entra never vouches for a personal Microsoft account" do
    raw_info = { "xms_edov" => true, "tid" => OmniAuth::Strategies::EntraId::CONSUMERS_TENANT_GUID }
    assert_nil Identity.verified_email(auth(provider: "entra_id", raw_info: raw_info))
  end

  def entra_auth(token:)
    OmniAuth::AuthHash.new(provider: "entra_id", uid: "u", info: { email: "jana@firma.sk" },
                           credentials: { token: token }, extra: { raw_info: { "xms_edov" => true } })
  end

  def jwt(claims)
    JWT.encode(claims, nil, "none")
  end

  test "Entra does not vouch when the access token carries its own email or xms_edov claim" do
    assert_nil Identity.verified_email(entra_auth(token: jwt("email" => "victim@firma.sk")))
    assert_nil Identity.verified_email(entra_auth(token: jwt("xms_edov" => true)))
  end

  test "Entra vouches when the access token is a Graph token without those claims or is opaque" do
    graph = jwt("aud" => "00000003-0000-0000-c000-000000000000", "upn" => "jana@firma.sk")
    assert_equal "jana@firma.sk", Identity.verified_email(entra_auth(token: graph))
    assert_equal "jana@firma.sk", Identity.verified_email(entra_auth(token: "opaque-access-token"))
    assert_equal "jana@firma.sk", Identity.verified_email(auth(provider: "entra_id", email: "jana@firma.sk", raw_info: { "xms_edov" => true }))
  end

  test "an unknown provider never vouches" do
    assert_nil Identity.verified_email(auth(provider: "github"))
  end
end
