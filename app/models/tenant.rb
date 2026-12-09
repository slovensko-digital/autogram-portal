# == Schema Information
#
# Table name: tenants
#
#  id                   :bigint           not null, primary key
#  api_token_public_key :string
#  features             :string           default([]), not null, is an Array
#  name                 :string           not null
#  plan                 :string           default("basic"), not null
#  plan_changed_at      :datetime
#  created_at           :datetime         not null
#  updated_at           :datetime         not null
#
# Indexes
#
#  index_tenants_on_plan  (plan)
#
class Tenant < ApplicationRecord
  include Tenant::Usage
  include Tenant::Retention

  AVAILABLE_FEATURES = %w[archivation api].freeze

  enum :plan, { basic: "basic", pro: "pro" }, validate: true

  has_many :memberships, dependent: :destroy
  has_many :users, through: :memberships
  has_many :owner_memberships, -> { owner }, class_name: "Membership"
  has_many :owners, through: :owner_memberships, source: :user
  has_many :bundles, dependent: :destroy
  has_many :contracts, dependent: :destroy
  has_many :contract_validation_records, dependent: :destroy
  has_many :exports, class_name: "TenantExport", dependent: :destroy

  validates :name, presence: true
  validate :members_fit_plan, if: :plan_changed?
  validate :api_token_public_key_is_valid, if: -> { api_token_public_key.present? && api_token_public_key_changed? }

  before_validation :normalize_features
  before_save :track_plan_change, if: :plan_changed?

  scope :with_feature, ->(feature) { where("? = ANY(features)", feature.to_s) }

  def self.create_personal_for!(user)
    transaction do
      create!(name: user.name.presence || user.email).tap do |tenant|
        tenant.memberships.create!(user: user, role: :owner)
      end
    end
  end

  def feature_enabled?(feature)
    features.include? feature.to_s
  end

  def archivation_enabled?
    feature_enabled?(:archivation)
  end

  def api_enabled?
    feature_enabled?(:api)
  end

  # nil means unlimited
  def max_members
    limits.max_members
  end

  def can_add_member?
    max_members.nil? || memberships.count < max_members
  end

  # Documents can be exported by PRO tenants and, until their documents are deleted, by Basic tenants that
  # have just left PRO.
  def documents_exportable?
    pro? || (basic? && in_plan_change_grace?)
  end

  def owner?(user)
    user.present? && memberships.owner.exists?(user: user)
  end

  # A Basic tenant is a personal account: it is presented by its owner's
  # self-chosen name together with their email, which identifies the sender.
  def sender_display_name
    owner = owners.first if basic?
    return name unless owner

    [ owner.name.presence, owner.email ].compact.uniq.join(" - ")
  end

  # Author notifications of a bundle or contract go to its author while they are a member. Without
  # one (sent through the API, created before authors were recorded, or the author left), they go
  # to the owners. Whoever caused the notification never gets it.
  def notification_recipients(author: nil, except: nil)
    recipients = author && users.exists?(author.id) ? [ author ] : owners.to_a
    recipients - [ except ]
  end

  private

  def track_plan_change
    self.plan_changed_at = Time.current if persisted?
  end

  def normalize_features
    self.features = Array(features).map(&:to_s).reject(&:blank?).uniq & AVAILABLE_FEATURES
  end

  def members_fit_plan
    return if max_members.nil?
    return unless persisted? && memberships.count > max_members

    errors.add(:plan, :too_many_members, count: max_members)
  end

  def api_token_public_key_is_valid
    OpenSSL::PKey.read(api_token_public_key)
  rescue OpenSSL::PKey::PKeyError, ArgumentError
    errors.add(:api_token_public_key, :invalid)
  end
end
