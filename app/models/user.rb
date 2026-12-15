# == Schema Information
#
# Table name: users
#
#  id                     :bigint           not null, primary key
#  completed_onboardings  :jsonb            not null
#  confirmation_sent_at   :datetime
#  confirmation_token     :string
#  confirmed_at           :datetime
#  current_sign_in_at     :datetime
#  current_sign_in_ip     :string
#  email                  :string
#  encrypted_password     :string           default(""), not null
#  failed_attempts        :integer          default(0), not null
#  features               :text             default([]), is an Array
#  last_sign_in_at        :datetime
#  last_sign_in_ip        :string
#  locale                 :string           default("sk")
#  locked_at              :datetime
#  magic_link_used_at     :datetime
#  name                   :string
#  qscd                   :integer
#  reset_password_sent_at :datetime
#  reset_password_token   :string
#  sign_in_count          :integer          default(0), not null
#  unconfirmed_email      :string
#  unlock_token           :string
#  created_at             :datetime         not null
#  updated_at             :datetime         not null
#  last_tenant_id         :bigint
#
# Indexes
#
#  index_users_on_confirmation_token    (confirmation_token) UNIQUE
#  index_users_on_email                 (email) UNIQUE
#  index_users_on_last_tenant_id        (last_tenant_id)
#  index_users_on_reset_password_token  (reset_password_token) UNIQUE
#  index_users_on_unlock_token          (unlock_token) UNIQUE
#
# Foreign Keys
#
#  fk_rails_...  (last_tenant_id => tenants.id) ON DELETE => nullify
#
class User < ApplicationRecord
  devise :magic_link_authenticatable, :omniauthable, :registerable, :confirmable, :validatable, :lockable

  # Magic links work once: using one changes magic_link_used_at (SingleUseMagicLinkTokenizer).
  generates_token_for :magic_link, expires_in: passwordless_login_within do
    magic_link_used_at
  end

  attribute :features, :string, array: true, default: []
  AVAILABLE_FEATURES = %w[admin federation].freeze

  has_many :memberships, dependent: :destroy
  has_many :tenants, through: :memberships
  belongs_to :last_tenant, class_name: "Tenant", optional: true
  has_many :identities, dependent: :destroy
  has_many :signers, dependent: :destroy
  has_many :policy_consents, class_name: "UserPolicyConsent", dependent: :destroy
  has_many :terms_change_notices, dependent: :delete_all

  enum :qscd, {
    none: 0,
    eid_2013: 1, eid_2021: 2, eid_2022: 3, eid_2024: 4,
    dpb_2014: 5, dpb_2020: 6, dpb_2023: 7,
    cz_eid_2012: 8, cz_eid_2018: 9,
    ica_securestore: 10, monet_proid: 11, gemalto_idprime: 12, pkcs11_other: 13,
    dpb_2022: 14
  }, prefix: true

  # QSCD choices grouped as offered in onboarding (qscd_check), newest first.
  # Slovak documents issued before 1.12.2022 cannot create qualified signatures any more (the last of them
  # since 28.9.2026) and are offered as one choice per kind: eid_2013 and dpb_2020. Residence permits issued
  # from 1.12.2022 to 17.10.2023, which dpb_2020 used to cover as well, are dpb_2022. The choices for a part
  # of those documents are no longer offered: eid_2021 (ID cards issued from 21.6.2021 to 30.11.2022) and
  # dpb_2014 (residence permits issued before 10.7.2020). Users, cookies and signing sessions that still hold
  # a document that cannot sign are asked for the document again.
  QSCD_GROUPS = {
    sk_eid: [ "eid_2024", "eid_2022", "eid_2013" ],
    sk_dpb: [ "dpb_2023", "dpb_2022", "dpb_2020" ],
    cz_eid: [ "cz_eid_2018", "cz_eid_2012" ],
    tokens: [ "ica_securestore", "monet_proid", "gemalto_idprime", "pkcs11_other" ]
  }.freeze
  MOBILE_QSCDS = [ "eid_2022", "eid_2024", "dpb_2023" ].freeze
  LEGACY_QSCDS = [ "eid_2013", "eid_2021", "dpb_2014", "dpb_2020", "cz_eid_2012" ].freeze

  validates :locale, inclusion: { in: I18n.available_locales.map(&:to_s) }, allow_nil: true
  validates :agree_to_policies, acceptance: true, on: :create

  # Every user has a personal Basic tenant, including users invited to an organization.
  after_create :create_personal_tenant
  before_destroy :release_tenants, prepend: true

  # Returns nil for an email address the provider does not vouch for and for a brand-new
  # one; the caller tells them apart and collects consent for the latter.
  def self.find_or_link_from_provider_data(auth, locale: nil)
    email = Identity.verified_email(auth)

    identity = Identity.find_by(provider: auth.provider, uid: auth.uid)
    if identity
      identity.user.confirm_verified_email(email)
      return identity.user
    end

    return nil if email.nil?

    user = find_for_authentication(email: email)
    return nil unless user

    user.update!(name: auth.info.name) if user.name.blank?
    identity = user.identities.find_or_initialize_by(provider: auth.provider)
    identity.update!(uid: auth.uid)
    user.confirm_verified_email(email)
    user
  end

  def confirm_verified_email(verified_email)
    return if verified_email.blank? || confirmed? || pending_reconfirmation?
    return unless verified_email.casecmp?(email)

    confirm
  end

  # Before a version takes effect (PolicyVersions.in_force?) consent with an earlier one is enough.
  def accepted_current_policies?
    PolicyVersions.current.all? do |policy_type, version|
      consents = policy_consents.where(policy_type: policy_type)
      consents = consents.where(policy_version: version) if PolicyVersions.in_force?(version)
      consents.exists?
    end
  end

  def display_name
    if name.present?
      "#{name} <#{email}>"
    else
      email
    end
  end

  # Finds the user for +email+ (normalized like Devise sign-in) or creates one for
  # a tenant invitation. The invitation email carries the confirmation link
  # instead of Devise's own.
  def self.find_or_invite!(email, locale: nil)
    find_for_authentication(email: email) || new(email: email, locale: locale.presence || I18n.default_locale.to_s).tap do |user|
      user.skip_confirmation_notification!
      user.save!
    end
  end

  def member_of?(tenant)
    tenant.present? && memberships.exists?(tenant: tenant)
  end

  # Tenants the user cannot leave behind: they are the last owner, but others remain.
  def tenants_blocking_deletion
    tenants.merge(Membership.owner).select do |tenant|
      tenant.memberships.owner.where.not(user_id: id).none? && tenant.memberships.where.not(user_id: id).exists?
    end
  end

  def feature_enabled?(feature)
    features.include? feature.to_s
  end

  scope :with_feature, ->(feature) { where("? = ANY(features)", feature.to_s) }

  def admin?
    feature_enabled?(:admin)
  end

  def federation_enabled?
    feature_enabled?(:federation)
  end

  def onboarding_completed?(method)
    completed_onboardings.include?(method.to_s) && !User.legacy_eid_card?(qscd)
  end

  def mark_onboarding_complete!(method)
    unless onboarding_completed?(method)
      update!(completed_onboardings: completed_onboardings + [ method.to_s ])
    end
  end

  def self.legacy_eid_card?(qscd)
    qscd.present? && qscd.to_s.in?(LEGACY_QSCDS)
  end

  # :sk_eid, :sk_dpb, :cz_eid or :tokens; nil for an unknown value.
  def self.qscd_group(qscd)
    return if qscd.blank?

    QSCD_GROUPS.find { |_group, values| values.include?(qscd.to_s) }&.first
  end

  def self.mobile_qscd?(qscd)
    qscd.present? && qscd.in?(MOBILE_QSCDS)
  end

  private

  def create_personal_tenant
    tenant = Tenant.create_personal_for!(self)
    update_column(:last_tenant_id, tenant.id)
  end

  # Tenants where the user is the only member go away with the user; from shared
  # tenants only the membership is removed.
  def release_tenants
    if tenants_blocking_deletion.any?
      errors.add(:base, :last_tenant_owner)
      throw :abort
    end

    update_column(:last_tenant_id, nil) if last_tenant_id
    tenants.each do |tenant|
      tenant.destroy! if tenant.memberships.where.not(user_id: id).none?
    end
  end
end
