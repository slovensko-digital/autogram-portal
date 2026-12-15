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
class Identity < ApplicationRecord
  PROVIDER_NAMES = { "google_oauth2" => "Google", "entra_id" => "Microsoft" }.freeze

  belongs_to :user

  validates :provider, presence: true, uniqueness: { scope: :user_id }
  validates :uid, presence: true, uniqueness: { scope: :provider }

  def self.provider_name(provider)
    PROVIDER_NAMES.fetch(provider.to_s)
  end

  def self.verified_email(auth)
    email = auth.info.email.presence

    case auth.provider.to_s
    when "google_oauth2"
      email
    when "entra_id"
      email if entra_email_verified?(auth)
    end
  end

  def self.entra_email_verified?(auth)
    raw_info = auth.extra&.raw_info || {}
    domain_verified = [ true, "true" ].include?(raw_info["xms_edov"])
    personal_account = raw_info["tid"] == OmniAuth::Strategies::EntraId::CONSUMERS_TENANT_GUID
    own_claims = access_token_claims(auth.credentials&.token).keys & %w[email xms_edov]

    domain_verified && !personal_account && own_claims.empty?
  end
  private_class_method :entra_email_verified?

  def self.access_token_claims(token)
    return {} if token.blank?

    claims = JWT.decode(token, nil, false).first
    claims.is_a?(Hash) ? claims : {}
  rescue JWT::DecodeError
    {}
  end
  private_class_method :access_token_claims
end
