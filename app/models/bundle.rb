# == Schema Information
#
# Table name: bundles
#
#  id                           :bigint           not null, primary key
#  author_notifications_enabled :boolean          default(FALSE), not null
#  name                         :string
#  note                         :text
#  publicly_visible             :boolean          default(FALSE), not null
#  required_signatures          :integer
#  signing_rule                 :string           default("all"), not null
#  uuid                         :string           not null
#  created_at                   :datetime         not null
#  updated_at                   :datetime         not null
#  author_id                    :bigint
#  tenant_id                    :bigint           not null
#
# Indexes
#
#  index_bundles_on_author_id  (author_id)
#  index_bundles_on_tenant_id  (tenant_id)
#  index_bundles_on_uuid       (uuid)
#
# Foreign Keys
#
#  fk_rails_...  (author_id => users.id) ON DELETE => nullify
#  fk_rails_...  (tenant_id => tenants.id)
#
class Bundle < ApplicationRecord
  attr_accessor :allow_blank_recipient_emails

  belongs_to :tenant
  # Who sent the bundle from the web; it gets the author notifications (see Tenant#notification_recipients).
  belongs_to :author, class_name: "User", optional: true

  has_many :contracts, dependent: :destroy
  has_many :signature_field_preparations, through: :contracts
  has_many :paper_signatures, through: :contracts
  has_many :recipients, dependent: :destroy
  has_many :visible_recipients, -> { visible }, class_name: "Recipient", foreign_key: :bundle_id
  has_many :active_recipients, -> { active.visible }, class_name: "Recipient", foreign_key: :bundle_id
  has_many :withdrawn_recipients, -> { withdrawn }, class_name: "Recipient", foreign_key: :bundle_id
  has_one :webhook, dependent: :destroy
  has_one :postal_address, dependent: :destroy

  accepts_nested_attributes_for :contracts, allow_destroy: true
  accepts_nested_attributes_for :webhook, allow_destroy: true
  accepts_nested_attributes_for :postal_address, allow_destroy: true
  accepts_nested_attributes_for :recipients, allow_destroy: true

  before_validation :ensure_uuid, on: :create
  validates :uuid, presence: true, uniqueness: true
  validates :uuid, format: { with: /\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/, message: "must be a valid UUID" }
  validates :contracts, presence: true
  validates :signing_rule, inclusion: { in: %w[all any threshold] }
  validates :required_signatures, presence: true,
                                  numericality: { only_integer: true, greater_than: 0 },
                                  if: -> { signing_rule == "threshold" }

  # TODO: add a method to notify recipients later via API
  # after_create :notify_recipients
  after_save :recompute_superseded_state_if_rules_changed, if: :rules_changed?

  scope :publicly_visible, -> { where(publicly_visible: true) }
  scope :recipient_user, ->(user) {
    joins(:recipients)
      .merge(Recipient.active.visible)
      .where(recipients: { user: user })
  }
  # Bundles where +user+, as an active visible recipient, still has a document to sign.
  scope :pending_signature_of, ->(user) {
    where(id: unscoped.signer_contracts_of(user).merge(SignerContract.awaiting).select(:id))
  }
  scope :declined_by, ->(user) {
    where(id: unscoped.signer_contracts_of(user).merge(SignerContract.declined).select(:id))
  }
  # What "awaiting my signature" means for the user: something left to sign and nothing declined. Documents
  # whose scan awaits review are left to the organization.
  scope :awaiting_signature_of, ->(user) {
    where(id: unscoped.signer_contracts_of(user).merge(SignerContract.to_sign).select(:id))
      .where.not(id: unscoped.declined_by(user).select(:id))
  }
  # Bundles with a scan signed on paper that the organization has yet to review.
  scope :with_paper_scan_awaiting_review, -> {
    where(id: Contract.where(id: SignerContract.awaiting_paper_review.select(:contract_id)).select(:bundle_id))
  }
  # Bundles where everything +user+ has left to sign waits for the review of a scan signed on paper.
  scope :awaiting_paper_review_of, ->(user) {
    pending_signature_of(user)
      .where.not(id: unscoped.signer_contracts_of(user).merge(SignerContract.to_sign).select(:id))
      .where.not(id: unscoped.declined_by(user).select(:id))
  }
  scope :signer_contracts_of, ->(user) {
    joins(recipients: { recipient_signer: :signer_contracts })
      .merge(Recipient.active.visible)
      .where(recipients: { user_id: user.id })
  }

  def to_param
    uuid
  end

  # True when +tenant+ (the tenant the user works in) sent the bundle.
  def managed_by?(tenant)
    tenant.present? && self.tenant == tenant
  end

  def sender_display_name
    tenant.sender_display_name
  end

  def display_name
    name.presence || "#{I18n.t('bundles.display_name')} #{short_uuid}"
  end

  # When the retention of the tenant's plan deletes the bundle with its documents; nil when it is kept.
  def scheduled_deletion_at
    tenant.retention_deletion_at(created_at)
  end

  def completed?
    return threshold_met? && !awaiting_recipients? if active_recipients.exists?

    contracts.left_outer_joins(:content_versions).where(contract_content_versions: { id: nil }).none?
  end

  def bundle_state
    return :no_recipients unless active_recipients.exists?
    return :completed if completed?
    return :declined if declined_recipients?
    return :awaiting_review if paper_scan_awaiting_review?
    :awaiting
  end

  def paper_scan_awaiting_review?
    SignerContract.awaiting_paper_review.where(contract_id: contracts.select(:id)).exists?
  end

  def awaiting_recipients?(contract: nil)
    scope = active_recipients
      .joins(recipient_signer: :signer_contracts)
      .where(signer_contracts: { signed_at: nil, declined_at: nil, superseded_at: nil })
    scope = scope.where(signer_contracts: { contract_id: contract.id }) if contract
    scope.exists?
  end

  # Recipient mobile phones are only used for SMS verification of AdES signatures.
  def sms_verification_available?
    contracts.any?(&:ades_allowed?) && AutogramEnvironment.sms_provider.present?
  end

  def completed_recipients
    not_completed_ids = active_recipients
      .joins(recipient_signer: :signer_contracts)
      .where("signer_contracts.signed_at IS NULL OR signer_contracts.declined_at IS NOT NULL")
      .select(:id)
    active_recipients.where.not(id: not_completed_ids)
  end

  def notify_contract_signed(contract, signer, except: signer&.user)
    Notification::BundleContractSignedJob.perform_later(self, contract, signer: signer, except: except)
    withdraw_federation_invitation_for_signed_recipient(signer)

    supersede_pending_recipients! if threshold_met? && !completed?

    return unless completed?

    Notification::BundleCompletedJob.perform_later(self, signer: signer, except: except)

    Turbo::StreamsChannel.broadcast_replace_to(
      self,
      target: "bundle_#{uuid}_status",
      partial: "bundles/status",
      locals: { bundle: self }
    )
  end

  def should_notify_author?
    author_notifications_enabled? && webhook.blank?
  end

  def notify_recipients
    active_recipients.each(&:notify!)
  end

  # The documents of the bundle that count as sent for signature when +user+ is asked to sign them or
  # signs them (Contract#signature_request_for?).
  def signature_request_contracts_for(user)
    contracts.select { it.signature_request_for?(user) }
  end

  # A signer may start signing the bundle only when all its documents that would count for them fit the
  # monthly limit of the tenant, although each document counts only when it is signed.
  def signature_request_limit_reached_for?(user)
    counted_ids = UsageRecord.signature_request.where(contract_id: contracts.select(:id)).pluck(:contract_id)
    uncounted = signature_request_contracts_for(user).count { counted_ids.exclude?(it.id) }
    uncounted.positive? && !tenant.within_limit?(:signature_requests, uncounted)
  end

  def short_uuid
    uuid.first(8)
  end

  # Returns true when the signing rule is satisfied by the current number of fully-signed recipients.
  def threshold_met?
    return false unless active_recipients.exists?

    case signing_rule
    when "any"
      signed_recipients_count >= 1
    when "threshold"
      signed_recipients_count >= required_signatures.to_i
    else # "all"
      signed_recipients_count >= active_recipients.count
    end
  end

  # Number of recipients who have signed every contract in the bundle.
  def signed_recipients_count
    not_signed_ids = active_recipients
      .joins(recipient_signer: :signer_contracts)
      .where("signer_contracts.signed_at IS NULL")
      .select(:id)
    active_recipients.where.not(id: not_signed_ids).count
  end

  # Mark every still-awaiting signer_contract in this bundle as superseded, then
  # notify the affected recipients that their signature is no longer required.
  def supersede_pending_recipients!
    with_lock do
      awaiting_sc_ids = SignerContract
        .joins(signer: :recipient)
        .where(recipients: { bundle_id: id, withdrawn_at: nil, author_proxy: false }, signed_at: nil, declined_at: nil, superseded_at: nil)
        .pluck(:id)

      return if awaiting_sc_ids.empty?

      now = Time.current
      SignerContract.where(id: awaiting_sc_ids).update_all(superseded_at: now, updated_at: now)
      Session.pending.where(signer_contract_id: awaiting_sc_ids).find_each(&:canceled!)
      PaperSignature.open.where(signer_contract_id: awaiting_sc_ids).find_each(&:cancel!)

      affected_recipient_ids = SignerContract
        .joins(signer: :recipient)
        .where(id: awaiting_sc_ids)
        .pluck("recipients.id")
        .uniq

      Recipient.where(id: affected_recipient_ids).find_each do |recipient|
        recipient.revoke_active_access_grants!
        Federation::WithdrawRequestInvitationJob.perform_later(recipient, status: "superseded") if recipient.federated_recipient? && recipient.notified_at.present?
        Notification::RecipientNoLongerRequiredJob.perform_later(recipient)
      end
    end
  end

  # Recompute superseded state when signing rule or threshold changes.
  # If the threshold increases or changes, un-supersede recipients who no longer need to be superseded.
  # If the threshold was previously met but now isn't, un-supersede all recipients.
  def recompute_superseded_state_if_rules_changed
    with_lock do
      # Find all currently superseded signer contracts
      superseded_scs = SignerContract
        .joins(signer: :recipient)
        .where(recipients: { bundle_id: id, author_proxy: false }, superseded_at: nil..Float::INFINITY)

      return if superseded_scs.empty?

      # Check if the threshold is no longer met with new rules
      # If so, un-supersede all pending signatures
      if !threshold_met?
        # Clear superseded status for all contracts in this bundle
        now = Time.current
        superseded_scs.update_all(superseded_at: nil, updated_at: now)
        return
      end

      # If threshold is still met, check if any superseded recipients' signatures would
      # now contribute to the threshold (in case required_signatures decreased)
      # For "threshold" and "all" modes, we might need to un-supersede if the rule is looser
      # For now, we keep them superseded since threshold is still met
      # Future enhancement: Could re-evaluate on case-by-case basis if needed
    end
  end

  private

  def withdraw_federation_invitation_for_signed_recipient(signer)
    recipient = signer&.recipient&.reload
    return unless recipient.is_a?(Recipient)
    return unless recipient.federated_recipient?
    return unless recipient.notified_at.present?
    return unless recipient.signed?

    Federation::WithdrawRequestInvitationJob.perform_later(recipient, status: "signed")
  end

  def rules_changed?
    will_save_change_to_signing_rule? || will_save_change_to_required_signatures?
  end

  def declined_recipients?
    active_recipients
      .joins(recipient_signer: :signer_contracts)
      .where.not(signer_contracts: { declined_at: nil })
      .exists?
  end

  def ensure_uuid
    self.uuid ||= SecureRandom.uuid
  end
end
