# == Schema Information
#
# Table name: sessions
#
#  id                 :bigint           not null, primary key
#  completed_at       :datetime
#  error_message      :text
#  options            :jsonb
#  signing_started_at :datetime
#  status             :integer          default("pending"), not null
#  type               :string
#  created_at         :datetime         not null
#  updated_at         :datetime         not null
#  signer_contract_id :bigint           not null
#
# Indexes
#
#  index_sessions_on_signer_contract_id  (signer_contract_id)
#  index_sessions_on_type                (type)
#
# Foreign Keys
#
#  fk_rails_...  (signer_contract_id => signer_contracts.id)
#
class Session < ApplicationRecord
  class SignatureNoLongerRequiredError < StandardError
    def message
      I18n.t("bundles.sign.signature_no_longer_required")
    end
  end

  # The uploaded signed file is unusable; the signer can fix it and upload again.
  class InvalidSignedFileError < StandardError
    attr_reader :reason

    # Signers who upload the file by hand are told to upload a fixed one; signing apps send the file
    # themselves, so their signers only learn what is wrong and sign again from the error page.
    def initialize(reason, manual_upload: false)
      @reason = reason
      super(I18n.t(reason, scope: manual_upload ? "session.errors.manual_upload" : "session.errors"))
    end
  end

  # Reasons a signing app cannot sign the document as it was requested (its
  # signature level, its files or prepared fields), as opposed to reasons on the
  # signer's side such as the ID card.
  SIGNATURE_FORMAT_UNAVAILABILITY_REASONS = %i[multiple_files unsupported_signature_level prepared_signature_fields].freeze

  belongs_to :signer_contract

  delegate :contract, to: :signer_contract
  delegate :signer,   to: :signer_contract

  encrypts :options

  enum :status, {
    pending: 0,
    signed: 1,
    failed: 2,
    expired: 3,
    canceled: 4
  }

  validates :signing_started_at, presence: true
  validate :bundle_within_signature_request_limit, on: :create

  scope :recent, -> { order(created_at: :desc) }

  after_update_commit :handle_status_change, if: :saved_change_to_status?

  def recipient
    signer_contract.recipient
  end

  # Whether the signing app adds a timestamp on the portal's behalf, which counts towards the
  # monthly limit of the tenant.
  def adds_portal_timestamp?
    false
  end

  def iframe_param
    options&.dig("iframe").presence
  end

  def qscd_param
    options&.dig("qscd").presence
  end

  def bundle_contracts_total
    contract.bundle&.contracts&.count.to_i
  end

  def remaining_bundle_contracts_count
    bundle = contract.bundle
    return 0 unless bundle

    if recipient
      recipient.signer_contracts.awaiting.where(contract: bundle.contracts).count
    else
      bundle.contracts.to_a.count(&:awaiting_signature?)
    end
  end

  def bundle_signing_complete?
    contract.bundle.present? && remaining_bundle_contracts_count.zero?
  end

  # Signed one of several bundle documents, with others still waiting for the signer in the bundle.
  def more_bundle_documents_to_sign?
    contract.signed_through_bundle?(recipient: recipient) && bundle_contracts_total > 1 && !bundle_signing_complete?
  end

  def close_iframe_after_completion?
    return false unless iframe_param.present?
    return true unless contract.bundle.present?

    bundle_signing_complete?
  end

  def completion_event_payload
    {
      type: "agp-custom-event",
      status: "document-signed",
      contract_id: contract.uuid,
      bundle_id: contract.bundle&.uuid,
      total_contracts_count: bundle_contracts_total,
      remaining_contracts_count: remaining_bundle_contracts_count,
      bundle_completed: bundle_signing_complete?,
      close_iframe: close_iframe_after_completion?
    }
  end

  def error_event_payload
    {
      type: "agp-custom-event",
      status: "sign-error",
      contract_id: contract.uuid,
      bundle_id: contract.bundle&.uuid,
      error_message: error_message
    }
  end

  def not_pending?
    !pending?
  end

  def eidentita?
    is_a?(EidentitaSession)
  end

  def avm?
    is_a?(AvmSession)
  end

  def autogram?
    is_a?(AutogramSession)
  end

  def podpisuj?
    is_a?(PodpisujSession)
  end

  def ades_evidence?
    is_a?(AdesEvidenceSession)
  end

  def self.old_card?(qscd)
    User.legacy_eid_card?(qscd)
  end

  def self.multiple_files?(contract)
    contract.documents.count > 1
  end

  def self.available?(qscd, contract)
    raise NotImplementedError, "Subclasses must implement the .available?(qscd, contract) method"
  end

  # One update, so the error page broadcast on the status change already shows the message.
  def mark_failed!(message = nil)
    update!(status: :failed, error_message: message)
  end

  def accept_signed_file(signed_file)
    signer_contract.reload
    ensure_signature_still_required!

    decoded_signed_file = decode_signed_file!(signed_file)
    validation_result = validate_signed_file!(decoded_signed_file)

    ActiveRecord::Base.transaction do
      # Validation takes a while: the signature may have been completed meanwhile, e.g. by approving
      # a scan the signer submitted after opening this signing app.
      signer_contract.lock!
      ensure_signature_still_required!

      new_filename = generate_signed_filename
      new_content_type = new_filename.ends_with?(".asice") ? "application/vnd.etsi.asic-e+zip" : "application/pdf"
      version = contract.add_signed_content_version!(
        content: decoded_signed_file,
        filename: new_filename,
        content_type: new_content_type,
        origin: "signing"
      )
      contract.persist_validation_record!(
        contract_content_version: version,
        validation_result: validation_result,
        signed_content: decoded_signed_file,
        filename: new_filename,
        session: self
      )
      contract.tenant&.record_timestamps!(contract, source: :avm_signing, enforce: false) if adds_portal_timestamp?
      save!
    end

    signed!
    contract.sessions.pending.where.not(id: id).each(&:canceled!)
  end

  # A bundle signer signs once, and only while they are still asked to (not released, declined or
  # withdrawn); a standalone document can be signed again.
  def ensure_signature_still_required!
    required = contract.bundle.present? ? signer_contract.awaiting? : !signer_contract.superseded?
    raise SignatureNoLongerRequiredError unless required
  end

  def generate_signed_filename
    if contract.documents.count == 1
      original_filename = contract.documents.first.blob.filename.base
      return "#{original_filename}-signed.#{contract.signature_parameters.container.present? ? 'asice' : 'pdf'}"
    end

    "contract-#{id}-signed.#{contract.signature_parameters.container.present? ? 'asice' : 'pdf'}"
  end

  # Podpisuj signers upload the signed file by hand.
  def invalid_signed_file(reason)
    InvalidSignedFileError.new(reason, manual_upload: podpisuj?)
  end

  def decode_signed_file!(signed_file)
    decoded_signed_file = Base64.strict_decode64(signed_file.to_s)
    raise invalid_signed_file(:empty_payload) if decoded_signed_file.blank?

    decoded_signed_file
  rescue ArgumentError
    raise invalid_signed_file(:invalid_base64)
  end

  def validate_signed_file!(decoded_signed_file)
    validation_blob = ActiveStorage::Blob.create_and_upload!(
      io: StringIO.new(decoded_signed_file),
      filename: generate_signed_filename,
      content_type: inferred_signed_content_type
    )

    validation_document = Document.new(blob: validation_blob)
    validation_result = AutogramEnvironment.autogram_service.validate_signatures(validation_document)

    raise invalid_signed_file(:validation_failed) unless validation_result.valid_response?
    raise invalid_signed_file(:no_signatures) unless validation_result.has_signatures?
    raise invalid_signed_file(:invalid_signatures) unless validation_result.signatures.any? { |signature| signature.valid }

    ensure_signed_content_matches_contract!(validation_document)

    validation_result
  ensure
    validation_blob&.purge
  end

  def ensure_signed_content_matches_contract!(validation_document)
    # TODO: This check is currently only performed for Podpisuj sessions, but it should be extended to all session types.
    AutogramEnvironment.autogram_service.ensure_documents_equal(old: contract.documents, new: validation_document) if podpisuj?
  end

  def inferred_signed_content_type
    contract.signature_parameters.container.present? ? "application/vnd.etsi.asic-e+zip" : "application/pdf"
  end

  def handle_status_change
    signer_contract.complete_signature!(at: completed_at || Time.current) if signed?
    ActivityEvent.record_signature!(self) if signed?
    touch(:completed_at) unless pending?
    broadcast_status_change
  end

  # Nobody but the author may start signing a document that does not fit the monthly limit of the tenant.
  def bundle_within_signature_request_limit
    contract = signer_contract&.contract
    return unless contract

    return unless contract.signature_request_limit_reached_for?(signer_contract.signing_user)

    errors.add(:base, :signature_request_limit, sender: contract.tenant.sender_display_name)
  end

  def broadcast_status_change
    case status
    when "failed"
      broadcast_signing_error(error_message || "Signing failed")
    when "expired"
      broadcast_signing_error("Signing expired")
    when "signed"
      Turbo::StreamsChannel.broadcast_replace_to(
        self,
        target: "signature_apps_#{contract.uuid}",
        partial: "contracts/sessions/signed",
        locals: { session: self }
      )
    when "canceled"
      Turbo::StreamsChannel.broadcast_refresh_to(self)
    end
  end

  def broadcast_signing_error(error_message)
    Turbo::StreamsChannel.broadcast_replace_to(
      self,
      target: "signature_apps_#{contract.uuid}",
      partial: "contracts/sessions/session",
      locals: { session: self, recipient: recipient, iframe: iframe_param, qscd: qscd_param }
    )
  end
end
