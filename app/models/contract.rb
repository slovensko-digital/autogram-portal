# == Schema Information
#
# Table name: contracts
#
#  id                           :bigint           not null, primary key
#  allowed_methods              :string           default([]), is an Array
#  author_notifications_enabled :boolean          default(FALSE), not null
#  uuid                         :string           not null
#  created_at                   :datetime         not null
#  updated_at                   :datetime         not null
#  author_id                    :bigint
#  bundle_id                    :bigint
#  tenant_id                    :bigint
#
# Indexes
#
#  index_contracts_on_author_id  (author_id)
#  index_contracts_on_bundle_id  (bundle_id)
#  index_contracts_on_tenant_id  (tenant_id)
#  index_contracts_on_uuid       (uuid)
#
# Foreign Keys
#
#  fk_rails_...  (author_id => users.id) ON DELETE => nullify
#  fk_rails_...  (bundle_id => bundles.id)
#  fk_rails_...  (tenant_id => tenants.id)
#
class Contract < ApplicationRecord
  ValidationEntry = Struct.new(:label, :validation_result, :document_hash, keyword_init: true)
  PREPARED_SIGNATURE_FIELDS_ORIGIN = "prepared_signature_fields".freeze
  NON_FINALIZED_CONTENT_VERSION_ORIGINS = [ PREPARED_SIGNATURE_FIELDS_ORIGIN ].freeze
  MissingSignedDocument = Struct.new(:contract) do
    def attached?
      false
    end

    def blank?
      true
    end

    def present?
      false
    end
  end

  belongs_to :tenant, optional: true
  belongs_to :bundle, optional: true
  # Who uploaded the contract on the web; it gets the author notifications (see Tenant#notification_recipients).
  belongs_to :author, class_name: "User", optional: true

  has_many :signer_contracts, dependent: :destroy
  has_many :signers, through: :signer_contracts
  has_many :recipients, through: :signers
  has_many :content_versions, -> { order(version_number: :desc, id: :desc) }, class_name: "ContractContentVersion", dependent: :destroy
  has_many :contract_validation_records, dependent: :nullify
  has_one :signature_parameters, class_name: "Ades::SignatureParameters", dependent: :destroy, required: true
  has_many :documents, -> { order(:id) }, dependent: :destroy
  has_many :signature_field_preparations, dependent: :destroy
  has_many :sessions, through: :signer_contracts
  has_many :paper_signatures, through: :signer_contracts

  accepts_nested_attributes_for :documents, allow_destroy: true, reject_if: proc { |attributes| attributes["blob"].blank? }
  accepts_nested_attributes_for :signature_parameters

  # "qes" signs through the integrated apps (Autogram, AVM, eIdentita); "standalone_qes"
  # lets the signer download the document, sign it in a standalone app (e.g. Podpisuj)
  # and upload it back. Standalone signing is available wherever QES is.
  QUALIFIED_METHODS = %w[qes standalone_qes].freeze
  ALLOWED_METHODS = ENV.fetch("ALLOWED_METHODS", "qes,ades").split(",").map(&:strip).then do |methods|
    methods.include?("qes") ? methods | [ "standalone_qes" ] : methods
  end
  # Contracts uploaded to sign oneself also offer standalone apps; requests for signatures do not by default.
  OWN_SIGNING_DEFAULT_METHODS = ((QUALIFIED_METHODS & ALLOWED_METHODS).presence || [ "qes" ]).freeze
  attribute :allowed_methods, default: [ "qes" ]
  # Set for uploads that are sent for signature anyway (API); bundled contracts always require it.
  attribute :signing_required, :boolean, default: false

  validate :validate_allowed_methods
  validates :signature_parameters, presence: true, if: :qualified_signing_allowed?
  validate :validate_documents
  validate :validate_signature_parameters, if: -> { signature_parameters.present? }
  validates :uuid, presence: true, uniqueness: true
  validates_associated :signature_parameters
  validate :tenant_matches_bundle, if: :bundle
  validate :signing_supported_when_required
  validate :documents_fit_size_limit
  validate :documents_fit_tenant_limits, if: :tenant

  before_validation :ensure_uuid, on: :create
  before_validation :inherit_tenant_from_bundle
  before_validation :expand_asice_container_documents, on: :create
  before_validation :unwrap_cms_signed_document, on: :create
  before_validation :initialize_signature_parameters
  after_create :associate_with_bundle_recipients
  after_commit :schedule_existing_signed_content_capture, on: :create
  after_commit :record_upload_activity, on: :create

  scope :anonymous, -> { where(tenant_id: nil, bundle_id: nil) }
  scope :awaiting_signature_for, ->(user) {
    joins(signer_contracts: { signer: :recipient })
      .where(signer_contracts: { signed_at: nil, declined_at: nil })
      .where(signers: { type: "RecipientSigner" })
      .where(recipients: { user_id: user.id, withdrawn_at: nil })
      .distinct
    }
  scope :standalone, -> { where(bundle_id: nil) }

  def to_param
    uuid
  end

  def available_signature_methods
    ALLOWED_METHODS
  end

  # Contracts uploaded without an account. Bundled contracts always belong to
  # the tenant of their bundle, so they are never anonymous.
  def anonymous?
    tenant.nil? && bundle.nil?
  end

  # A document of a tenant counts as sent for signature (monthly limit, PRO billing) once anyone but the
  # user who uploaded it is asked to sign it or signs it: a colleague, an invited recipient or whoever
  # opens its link. +user+ is nil for signers without an account; documents without an author (API, older
  # ones) count for everyone. Signing one's own document is free.
  def signature_request_for?(user)
    tenant.present? && (author_id.nil? || user&.id != author_id)
  end

  def signature_request_limit_reached_for?(user)
    return false unless signature_request_for?(user)
    return bundle.signature_request_limit_reached_for?(user) if bundle

    !tenant.signature_requests_counted?(self) && !tenant.within_limit?(:signature_requests)
  end

  # The signature is already made, so the document is counted even beyond the limit. Remembers when a
  # counted document was first signed by someone else than its author.
  def record_signature_request_on_signing!(user)
    return unless signature_request_for?(user)

    tenant.record_signature_requests!(self, source: bundle ? :recipient_signature : :standalone_signature, enforce: false)
    UsageRecord.signature_request.where(contract: self, signed_at: nil).update_all(signed_at: Time.current)
  end

  # True when +tenant+ (the tenant the user works in) owns the contract.
  def managed_by?(tenant)
    tenant.present? && self.tenant == tenant
  end

  def available_signature_methods_for(next_step:, signature_format: signature_parameters&.format)
    available_signature_methods.dup
  end

  # Signing methods the signer can choose from, in the order they are offered.
  # AdES needs a recipient to verify, so it is not offered to anyone else.
  def signing_methods_for(recipient: nil, embedded: false)
    methods = []
    methods << "electronic" if qualified_signing_allowed?
    methods << "ades" if AdesEvidenceSession.available?(self, recipient: recipient)
    methods << "paper" if paper_signing_available_for?(recipient, embedded: embedded)
    methods << "visual" if allowed_methods.include?("visual") && visual_signing_allowed?
    methods
  end

  # Signers who may open the bundle sign its contracts there. Anyone else with a link to a bundled
  # contract (e.g. an integrator embedding just the contract) signs it on the contract page.
  def signed_through_bundle?(recipient: nil)
    bundle.present? && (recipient.present? || bundle.publicly_visible?)
  end

  def notify_signed!(signer: nil, except: signer&.user)
    Notification::ContractSignedJob.perform_later(self, signer: signer, except: except) if should_notify_author?

    bundle.notify_contract_signed(self, signer, except: except) if bundle.present?

    Turbo::StreamsChannel.broadcast_refresh_to(self)
  end

  def latest_content_version
    if association(:content_versions).loaded?
      content_versions.max_by { |version| [ version.version_number.to_i, version.id.to_i ] }
    else
      content_versions.first
    end
  end

  def signed_document_versions
    association(:content_versions).loaded? ? content_versions.sort_by { |version| [ -version.version_number.to_i, -version.id.to_i ] } : content_versions
  end

  def latest_source_content_version
    latest_content_version
  end

  def latest_finalized_content_version
    version = latest_source_content_version
    return if version.blank? || NON_FINALIZED_CONTENT_VERSION_ORIGINS.include?(version.origin)

    version
  end

  def signed_document
    latest_finalized_content_version&.file || MissingSignedDocument.new(self)
  end

  def signed_document_attached?
    latest_finalized_content_version&.file&.attached? || false
  end

  def private_signature_evidence_records
    SignatureEvidenceRecord
      .where(session_id: sessions.select(:id))
      .with_attached_private_evidence_package
      .order(created_at: :desc)
      .select { |record| record.private_evidence_package.attached? }
  end

  def source_document_attached?
    latest_source_content_version&.file&.attached? || false
  end

  def source_document_is_pdf?
    latest_source_content_version&.content_type == "application/pdf"
  end

  def source_document_is_asice?
    latest_source_content_version&.content_type == "application/vnd.etsi.asic-e+zip"
  end

  def prepared_signature_fields_source_attached?
    latest_prepared_signature_fields_content_version&.file&.attached? || false
  end

  # Pass identify: false when content_type is exact; Marcel takes e.g. an enveloping CMS with a PDF inside for a PDF.
  def add_signed_content_version!(content:, filename:, content_type:, origin:, created_at: Time.current, identify: true)
    raise "Contract must be persisted before adding signed content versions" unless persisted?

    version = content_versions.build(
      version_number: next_content_version_number,
      origin: origin,
      created_at: created_at,
      updated_at: created_at
    )
    version.file.attach(
      io: StringIO.new(content),
      filename: filename,
      content_type: content_type,
      identify: identify
    )
    version.save!
    version
  end

  def documents_to_sign
    return documents unless source_document_attached?

    [ latest_source_content_version.document ]
  end

  def signature_validation_results
    if source_document_attached?
      [ latest_source_content_version&.validation_result ]
    else
      documents.map(&:validation_result)
    end.compact
  end

  def has_cryptographic_signatures?
    signature_validation_results.any?(&:has_signatures?)
  rescue StandardError
    false
  end

  def pades_signed?
    signature_validation_results.any? do |validation_result|
      validation_result.has_signatures? && validation_result.documentInfo[:signatureForm] == "PAdES"
    end
  rescue StandardError
    false
  end

  def pades_field_preparation_allowed?
    bundle.present? && documents.one? && documents.first.is_pdf? && signature_parameters&.format == "PAdES" && !has_cryptographic_signatures?
  end

  def pades_field_preparation_allowed_for?(tenant)
    pades_field_preparation_allowed? && bundle.present? && bundle.managed_by?(tenant)
  end

  # True once every recipient still awaiting this contract has a prepared signature field,
  # so the author no longer needs to be prompted to create them.
  def pades_signature_fields_prepared_for_all_recipients?
    return false if bundle.blank?

    prepared_recipient_ids = signature_field_preparations.pluck(:recipient_id)
    return false if prepared_recipient_ids.empty?

    awaiting_recipient_ids = bundle.active_recipients.awaiting_contract(self).pluck(:id)
    return false if awaiting_recipient_ids.empty?

    (awaiting_recipient_ids - prepared_recipient_ids).empty?
  end

  def prepared_signature_field_preparation_for(recipient:)
    return if recipient.blank? || !prepared_signature_fields_source_attached?

    signature_field_preparations.find_by(recipient: recipient, document: documents.first)
  end

  def prepared_signature_field_appearance_required_for?(recipient: nil, signer_contract: nil)
    recipient ||= signer_contract&.recipient
    preparation = prepared_signature_field_preparation_for(recipient: recipient)
    return false if preparation.blank?

    signer_contract ||= recipient&.recipient_signer&.signer_contracts&.find_by(contract: self)
    return true if signer_contract.blank?

    signer_contract.latest_signature_field_appearance_for(preparation.document).blank?
  end

  def visual_signing_allowed?
    !pades_signed?
  end

  # Signature parameters get no format when the document is signed in a form no signature can be added to
  # (e.g. an enveloping CMS); such contracts are only validated, shown and downloaded. Reading the stored
  # format spares the signing pages a validation.
  def signing_supported?
    signature_parameters.nil? || signature_parameters.format.present?
  end

  # Signing on paper is for invited local recipients of a single PDF; embedded pages never offer it.
  def paper_signing_available_for?(recipient, embedded: false)
    return false if embedded || recipient.nil?

    allowed_methods.include?("scan") &&
      recipient.active? && recipient.visible? && !recipient.federated_recipient? &&
      documents.one? && documents.first.is_pdf?
  end

  def ades_allowed?
    allowed_methods.include?("ades")
  end

  def qualified_signing_allowed?
    Array(allowed_methods).intersect?(QUALIFIED_METHODS)
  end

  def standalone_qes_allowed?
    allowed_methods.include?("standalone_qes")
  end

  def latest_visual_signature_stamps
    VisualStamp.joins(:signer_contract)
               .where(signer_contracts: { contract_id: id }, purpose: VisualStamp.purposes[:visual_method])
               .includes(signer_contract: :signer, image_attachment: :blob)
               .order(created_at: :desc)
  end

  def documents_to_sign_for(signer_contract: nil)
    source_documents = documents_to_sign
    return source_documents unless signer_contract && source_documents.one? && !source_document_attached?

    prepared_stamp = signer_contract.latest_qes_visual_stamp_for(documents.first)
    return source_documents unless prepared_stamp&.file&.attached?

    [ prepared_stamp.stamped_document ]
  end

  # Signed once no recipient is awaiting and the document carries an electronic signature or a
  # signature made on paper was approved (a scan never becomes the signed document).
  def awaiting_signature?
    bundle&.awaiting_recipients?(contract: self) || (!signed_document_attached? && !paper_signatures.approved.exists?)
  end

  def visual_signed?
    signed_document_attached? && latest_finalized_content_version&.origin == "visual"
  end

  def extendable_signatures?(target_level: "T")
    return latest_content_version.extendable_signatures?(target_level: target_level) if signed_document_attached?

    return false unless documents.count == 1
    documents.first.extendable_signatures?(target_level: target_level)
  end

  def available_extension_target_levels
    return latest_content_version.available_extension_target_levels if signed_document_attached?

    return [] unless documents.count == 1
    documents.first.available_extension_target_levels
  end

  # Each extension adds a timestamp that counts towards the monthly limit of the tenant.
  def extend_signatures!(target_level: "T", source_content_version: latest_content_version, usage_source: :extension)
    return unless extendable_signatures?(target_level: target_level)

    tenant&.ensure_within_limit!(:timestamps)

    source_document = source_content_version&.document || documents.first
    raise "No signed content is available for extension" if source_document.blank?

    extended_content = AutogramEnvironment.autogram_service.extend_signatures(source_document, target_level: target_level)
    # Extension keeps the format of the signed document.
    version = add_signed_content_version!(
      content: extended_content,
      filename: source_document.filename,
      content_type: source_document.content_type,
      origin: "extension",
      identify: false
    )
    tenant&.record_timestamps!(self, source: usage_source, enforce: false)
    persist_validation_record!(contract_content_version: version)
    version
  end

  def current_avm_session
    sessions.where(type: "AvmSession", status: :pending)
            .order(created_at: :desc).first
  end

  def has_active_avm_session?
    current_avm_session.present? && !current_avm_session.expired?
  end

  def current_eidentita_session
    sessions.where(type: "EidentitaSession", status: :pending)
            .order(created_at: :desc).first
  end

  def has_active_eidentita_session?
    current_eidentita_session.present?
  end

  def current_autogram_session
    sessions.where(type: "AutogramSession", status: :pending)
            .order(created_at: :desc).first
  end

  def has_active_autogram_session?
    current_autogram_session.present?
  end

  def should_notify_author?
    author_notifications_enabled? && tenant.present? && bundle.nil? && !awaiting_signature?
  end

  def short_uuid
    uuid.first(8)
  end

  def display_name
    documents.first.blob.filename
  end

  # When the retention of the tenant's plan deletes the contract (a bundled one together with its bundle);
  # nil when it is kept.
  def scheduled_deletion_at
    bundle ? bundle.scheduled_deletion_at : tenant&.retention_deletion_at(created_at)
  end

  def validation_result
    validation_results.first&.validation_result
  end

  def validation_results
    if source_document_attached?
      content_version = latest_source_content_version
      [ ValidationEntry.new(
          label: content_version.filename.to_s,
          validation_result: content_version.validation_result,
          document_hash: Digest::SHA256.hexdigest(content_version.content)
        ) ]
    else
      documents.map do |document|
        ValidationEntry.new(
          label: document.filename.to_s,
          validation_result: document.validation_result,
          document_hash: Digest::SHA256.hexdigest(document.content)
        )
      end
    end
  end

  def replace_prepared_signature_field_content_versions!
    content_versions.where(origin: PREPARED_SIGNATURE_FIELDS_ORIGIN).destroy_all
  end

  def add_prepared_signature_fields_content_version!(content:, filename:, content_type:, created_at: Time.current)
    replace_prepared_signature_field_content_versions!
    add_signed_content_version!(
      content: content,
      filename: filename,
      content_type: content_type,
      origin: PREPARED_SIGNATURE_FIELDS_ORIGIN,
      created_at: created_at
    )
  end

  def persist_validation_record!(contract_content_version: latest_content_version, validation_result: nil, signed_content: nil, filename: nil, session: nil)
    return unless tenant&.archivation_enabled?
    # return if contract_content_version.blank?

    signed_content ||= contract_content_version.content
    filename ||= contract_content_version.filename
    validation_result ||= contract_content_version.validation_result(skip_cache: true)

    # return if signed_content.blank? || filename.blank?
    # return if validation_result.blank? || !validation_result.valid_response? || !validation_result.has_signatures?

    ContractValidationRecord.capture!(
      contract: self,
      contract_content_version: contract_content_version,
      validation_result: validation_result,
      signed_content: signed_content,
      filename: filename,
      session: session
    )
  end

  private

  def ensure_uuid
    self.uuid ||= SecureRandom.uuid
  end

  def validate_allowed_methods
    return errors.add(:allowed_methods, "can't be blank") if allowed_methods.blank?

    invalid_methods = allowed_methods - ALLOWED_METHODS
    errors.add(:allowed_methods, "contains invalid values: #{invalid_methods.join(', ')}") if invalid_methods.any?
  end

  def validate_documents
    if documents.empty?
      errors.add(:documents, "must have at least one document")
    end
  end

  def kept_documents
    documents.reject(&:marked_for_destruction?)
  end

  # Files are added only to a new contract or through loaded (nested) documents.
  def documents_may_change?
    new_record? || association(:documents).loaded?
  end

  def documents_byte_size(documents)
    documents.sum { |document| document.blob.attached? ? document.blob.byte_size.to_i : 0 }
  end

  def documents_fit_size_limit
    max = PlanLimits.max_document_bytes
    return if max.nil? || !documents_may_change?
    return if documents_byte_size(kept_documents) <= max

    errors.add(:base, :too_large, max: PlanLimits::Exceeded.format(:document_size, max))
  end

  # A contract that newly belongs to the tenant (created or claimed after sign-in) takes up one
  # of its stored documents, and every new file takes up its storage.
  def documents_fit_tenant_limits
    joins_tenant = new_record? || will_save_change_to_tenant_id?
    if joins_tenant && !tenant.within_limit?(:stored_documents)
      errors.add(:base, :stored_documents_limit, max: tenant.limit_of(:stored_documents))
    end

    added_documents = if joins_tenant
      kept_documents
    elsif documents_may_change?
      kept_documents.select(&:new_record?)
    else
      []
    end
    added_bytes = documents_byte_size(added_documents)
    if added_bytes.positive? && !tenant.within_limit?(:storage, added_bytes)
      errors.add(:base, :storage_limit, max: PlanLimits::Exceeded.format(:storage, tenant.limit_of(:storage)))
    end
  end

  def validate_signature_parameters
    signature_parameters.validate(errors)
  end

  def ensure_uuid
    self.uuid ||= SecureRandom.uuid
  end

  def initialize_signature_parameters
    build_signature_parameters unless signature_parameters
  end

  def inherit_tenant_from_bundle
    self.tenant ||= bundle&.tenant
  end

  def tenant_matches_bundle
    errors.add(:tenant, :bundle_mismatch) unless tenant == bundle.tenant
  end

  def signing_supported_when_required
    required = signing_required || (bundle.present? && (new_record? || will_save_change_to_bundle_id?))
    errors.add(:base, :signing_unsupported) if required && signature_parameters && !signature_parameters.signing_supported?
  end

  def latest_prepared_signature_fields_content_version
    if association(:content_versions).loaded?
      content_versions
        .select { |version| version.origin == PREPARED_SIGNATURE_FIELDS_ORIGIN }
        .max_by { |version| [ version.version_number.to_i, version.id.to_i ] }
    else
      content_versions.where(origin: PREPARED_SIGNATURE_FIELDS_ORIGIN).first
    end
  end

  def expand_asice_container_documents
    return if signed_document_attached?
    return unless documents.one?

    container_document = documents.first
    return unless container_document&.blob&.attached?
    return unless container_document.is_asice?

    extractor = AsiceContainerExtractor.new(container_document)
    extracted_documents = extractor.extract_documents
    return if extracted_documents.blank?

    self.documents = extracted_documents.map do |extracted_document|
      Document.new(blob: extracted_document.blob).tap do |document|
        document.build_xdc_parameters if extracted_document.xdcf
      end
    end
    build_signed_content_version(
      content: extractor.container_content,
      filename: container_document.filename,
      content_type: container_document.content_type,
      origin: "uploaded_signed"
    )
  rescue Zip::Error
    errors.add(:base, :damaged_asice_container)
  end

  # The document signed inside an enveloping CMS becomes the contract document (shown and previewed),
  # while the uploaded CMS is kept as the signed content its signatures are validated on.
  def unwrap_cms_signed_document
    return if signed_document_attached?
    return unless documents.one?

    signed_document = documents.first
    return unless signed_document&.blob&.attached?

    cms_content = signed_document.content
    extractor = CmsSignedDocumentExtractor.new(cms_content, filename: signed_document.filename)
    return unless extractor.cms_signed?

    self.documents = [
      Document.new(blob: ActiveStorage::Blob.create_and_upload!(
        io: StringIO.new(extractor.signed_content),
        filename: extractor.signed_filename,
        content_type: extractor.signed_content_type
      ))
    ]
    build_signed_content_version(
      content: cms_content,
      filename: signed_document.filename,
      content_type: CmsSignedDocumentExtractor::CONTENT_TYPE,
      origin: "uploaded_signed",
      identify: false
    )
  end

  def next_content_version_number
    versions = if association(:content_versions).loaded?
      content_versions.map(&:version_number)
    else
      content_versions.pluck(:version_number)
    end

    versions.compact.max.to_i + 1
  end

  def build_signed_content_version(content:, filename:, content_type:, origin:, created_at: Time.current, identify: true)
    blob = ActiveStorage::Blob.create_and_upload!(
      io: StringIO.new(content),
      filename: filename,
      content_type: content_type,
      identify: identify
    )

    content_versions.build(
      version_number: next_content_version_number,
      origin: origin,
      created_at: created_at,
      updated_at: created_at
    ).tap do |version|
      version.file.attach(blob)
    end
  end

  def capture_existing_signed_content!
    if latest_content_version.present?
      persist_validation_record!
      return
    end

    return unless documents.one?

    document = documents.first
    validation_result = document.validation_result(skip_cache: true)
    return unless validation_result.valid_response?
    return unless validation_result.has_signatures?

    version = add_signed_content_version!(
      content: document.content,
      filename: document.filename,
      content_type: document.content_type,
      origin: "uploaded_signed"
    )
    persist_validation_record!(
      contract_content_version: version,
      validation_result: validation_result,
      signed_content: document.content,
      filename: document.filename
    )
  end

  def schedule_existing_signed_content_capture
    return unless tenant&.archivation_enabled?
    return unless latest_content_version.present? || documents.one?

    ContractValidationRecordCaptureJob.perform_later(id)
  end

  def record_upload_activity
    ActivityEvent.record_upload!(self)
  end

  def associate_with_bundle_recipients
    return unless bundle.present? && bundle.active_recipients.any?

    now = Time.current
    inserts = bundle.active_recipients.map do |recipient|
      recipient_signer = recipient.recipient_signer || recipient.create_recipient_signer!
      { signer_id: recipient_signer.id, contract_id: id, created_at: now, updated_at: now }
    end
    SignerContract.insert_all(inserts, unique_by: [ :signer_id, :contract_id ])
  end
end
