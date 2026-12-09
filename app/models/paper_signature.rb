# == Schema Information
#
# Table name: paper_signatures
#
#  id                 :bigint           not null, primary key
#  return_reason      :text
#  reviewed_at        :datetime
#  status             :string           default("draft"), not null
#  submitted_at       :datetime
#  uuid               :string           not null
#  created_at         :datetime         not null
#  updated_at         :datetime         not null
#  reviewed_by_id     :bigint
#  signer_contract_id :bigint           not null
#
# Indexes
#
#  index_paper_signatures_on_open_signer_contract_id  (signer_contract_id) UNIQUE WHERE ((status)::text = ANY (ARRAY[('draft'::character varying)::text, ('submitted'::character varying)::text]))
#  index_paper_signatures_on_reviewed_by_id           (reviewed_by_id)
#  index_paper_signatures_on_signer_contract_id       (signer_contract_id)
#  index_paper_signatures_on_uuid                     (uuid) UNIQUE
#
# Foreign Keys
#
#  fk_rails_...  (reviewed_by_id => users.id) ON DELETE => nullify
#  fk_rails_...  (signer_contract_id => signer_contracts.id)
class PaperSignature < ApplicationRecord
  class InvalidUpload < StandardError
    attr_reader :reason

    def initialize(reason, **interpolations)
      @reason = reason
      super(I18n.t(reason, scope: "paper_signatures.errors", **interpolations))
    end
  end

  class NoLongerReviewable < StandardError; end

  OPEN_STATUSES = %w[draft submitted].freeze
  # Anyone with the signing link uploads into the sender's storage, so a draft is capped. Phones send
  # photos downsized by the browser, so the caps are far above a real scan.
  MAX_PAGES = 50
  MAX_FILE_BYTES = 25.megabytes

  belongs_to :signer_contract
  belongs_to :reviewed_by, class_name: "User", optional: true
  has_many :pages, -> { order(:position) }, class_name: "PaperSignaturePage", dependent: :destroy, inverse_of: :paper_signature
  has_one_attached :scan

  delegate :contract, :signer, :recipient, to: :signer_contract

  enum :status, { draft: "draft", submitted: "submitted", approved: "approved", returned: "returned", canceled: "canceled" }

  validates :return_reason, presence: true, if: :returned?

  before_validation :ensure_uuid, on: :create

  scope :open, -> { where(status: OPEN_STATUSES) }

  def self.open_for!(signer_contract)
    signer_contract.paper_signatures.open.first || transaction(requires_new: true) { signer_contract.paper_signatures.create! }
  rescue ActiveRecord::RecordNotUnique
    signer_contract.paper_signatures.open.first!
  end

  def to_param
    uuid
  end

  def open?
    OPEN_STATUSES.include?(status)
  end

  def reviewable?
    submitted? && signer_contract.awaiting?
  end

  def add_pages!(files)
    files = Array(files).select { |file| file.respond_to?(:read) }
    raise too_many_pages if files.size > MAX_PAGES

    uploads = files.map { |file| identify_upload(file) }
    raise InvalidUpload.new(:unsupported_file) unless acceptable_uploads?(uploads)

    pdf_upload = uploads.first if uploads.first[:content_type] == PaperScan::PDF_TYPE
    uploads = rendered_pages(pdf_upload) if pdf_upload

    added = with_lock do
      next [] unless draft?

      kept_pages = pdf_upload ? [] : pages.reload.to_a
      raise too_many_pages if kept_pages.size + uploads.size > MAX_PAGES

      max = PlanLimits.max_document_bytes
      raise InvalidUpload.new(:too_large) if max && kept_pages.sum { |page| page.file.byte_size } + uploads.sum { |upload| upload[:io].size } > max

      pages.destroy_all if pdf_upload
      position = pages.maximum(:position).to_i
      uploads.map do |upload|
        position += 1
        pages.create!(position: position, file: upload.merge(identify: false))
      end
    end

    pages.reset
    broadcast_refresh_to(self) if added.any?
    added
  end

  def remove_page!(page)
    removed = with_lock do
      next false unless draft?

      pages.find(page.id).destroy!
      renumber_pages!(pages.reload.to_a)
      true
    end

    broadcast_refresh_to(self) if removed
  end

  def move_page!(page, position)
    moved = with_lock do
      next false unless draft?

      page = pages.find(page.id)
      ordered = pages.reload.to_a
      ordered.delete(page)
      ordered.insert((position.to_i - 1).clamp(0, ordered.size), page)
      renumber_pages!(ordered)
      true
    end

    broadcast_refresh_to(self) if moved
  end

  def expected_page_count
    return @expected_page_count if defined?(@expected_page_count)

    document = contract.documents.first
    @expected_page_count = (stored_page_count(document.blob.blob) if document&.is_pdf?)
  end

  def uploaded_page_count
    return stored_page_count(scan.blob) if scan.attached?

    pages.size
  end

  def submit!
    snapshot = pages.reload.to_a
    return false unless draft? && snapshot.any?

    max = PlanLimits.max_document_bytes
    raise InvalidUpload.new(:too_large) if max && snapshot.sum { |page| page.file.byte_size } > max

    # Built outside the row lock, which cancel! (withdrawal, superseding) must not wait for.
    content = build_scan(snapshot)
    raise InvalidUpload.new(:too_large) if max && content.bytesize > max

    page_count = snapshot.size

    submitted = with_lock do
      next false unless draft? && pages.ids == snapshot.map(&:id)

      self.scan = { io: StringIO.new(content), filename: scan_filename, content_type: PaperScan::PDF_TYPE, identify: false, metadata: { "page_count" => page_count } }
      update!(status: :submitted, submitted_at: Time.current)
      true
    end

    if submitted
      broadcast_state_change
      Notification::PaperSignatureSubmittedJob.perform_later(self)
    end
    submitted
  rescue ActiveStorage::FileNotFoundError
    false # a page was removed while the scan was being built
  end

  def approve!(reviewer)
    transaction do
      lock_for_review!
      update!(status: :approved, reviewed_by: reviewer, reviewed_at: Time.current)
      pages.destroy_all
      signer_contract.complete_signature!(at: reviewed_at, except: reviewer)
      signer_contract.sessions.pending.find_each(&:canceled!)
    end

    broadcast_state_change
    Notification::PaperSignatureReviewedJob.perform_later(self)
  end

  def return!(reviewer, reason)
    transaction do
      lock_for_review!
      update!(status: :returned, reviewed_by: reviewer, reviewed_at: Time.current, return_reason: reason)
      pages.destroy_all
    end

    broadcast_state_change
    Notification::PaperSignatureReviewedJob.perform_later(self)
  end

  def cancel!
    canceled = with_lock do
      next false unless open?

      update!(status: :canceled)
      pages.destroy_all
      scan.purge_later if scan.attached?
      true
    end

    broadcast_state_change if canceled
  end

  private

  def ensure_uuid
    self.uuid ||= SecureRandom.uuid
  end

  def identify_upload(file)
    raise InvalidUpload.new(:file_too_large, size: MAX_FILE_BYTES / 1.megabyte) if file.size > MAX_FILE_BYTES

    # The type is read from the content, not from what the browser declares.
    content_type = Marcel::MimeType.for(file)
    file.rewind
    problem = PaperScan.image_problem(file, content_type) if PaperScan::IMAGE_TYPES.include?(content_type)
    raise InvalidUpload.new(problem) if problem

    { io: file, filename: file.original_filename.presence || "page", content_type: content_type }
  end

  def rendered_pages(pdf_upload)
    pdf = pdf_upload[:io].read
    page_count = PaperScan.page_count(pdf)
    raise InvalidUpload.new(:unreadable_pdf) unless page_count&.positive?
    raise too_many_pages if page_count > MAX_PAGES

    pictures = PaperScan.render_pages(pdf, max_pages: MAX_PAGES)
    raise InvalidUpload.new(:unreadable_pdf) unless pictures

    basename = File.basename(pdf_upload[:filename].to_s, ".*").presence || "page"
    pictures.each.with_index(1).map do |picture, number|
      { io: StringIO.new(picture), filename: "#{basename}-#{number}.jpg", content_type: "image/jpeg" }
    end
  ensure
    pdf_upload[:io].rewind
  end

  def stored_page_count(blob)
    return blob.metadata["page_count"] if blob.metadata.key?("page_count")

    PaperScan.page_count(blob.download).tap do |count|
      blob.update_columns(metadata: blob.metadata.merge("page_count" => count))
    end
  end

  def too_many_pages
    InvalidUpload.new(:too_many_pages, count: MAX_PAGES)
  end

  def acceptable_uploads?(uploads)
    types = uploads.map { |upload| upload[:content_type] }
    return false if types.empty?

    types == [ PaperScan::PDF_TYPE ] || types.all? { |type| PaperScan::IMAGE_TYPES.include?(type) }
  end

  def renumber_pages!(ordered)
    ordered.each.with_index(1) do |page, position|
      page.update!(position: position) if page.position != position
    end
  end

  def build_scan(snapshot)
    images = snapshot.map { |page| [ page.file.download, page.file.content_type ] }
    begin
      PaperScan.combine(images)
    rescue StandardError => e
      # Prawn::Errors::UnsupportedImageType, or whatever a damaged image makes Prawn raise.
      Rails.error.report(e, context: { paper_signature_id: id })
      raise InvalidUpload.new(:unsupported_file)
    end
  end

  def scan_filename
    "#{File.basename(contract.documents.first&.filename.to_s, '.*').presence || 'document'}-scan.pdf"
  end

  # In the order of Bundle#supersede_pending_recipients! and Recipient#withdraw!, so a review cannot
  # deadlock with them; locking the bundle also makes reviews of its scans see each other's signatures.
  def lock_for_review!
    contract.bundle.lock!
    signer_contract.lock!
    lock!
    raise NoLongerReviewable unless reviewable?
  end

  def broadcast_state_change
    broadcast_refresh_to(self)
    broadcast_refresh_to(contract)
  end
end
