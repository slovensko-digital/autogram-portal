# == Schema Information
#
# Table name: signer_contracts
#
#  id            :bigint           not null, primary key
#  declined_at   :datetime
#  signed_at     :datetime
#  superseded_at :datetime
#  created_at    :datetime         not null
#  updated_at    :datetime         not null
#  contract_id   :bigint           not null
#  signer_id     :bigint
#
# Indexes
#
#  index_signer_contracts_on_contract_and_signing_state  (contract_id,signed_at,declined_at)
#  index_signer_contracts_on_contract_id                 (contract_id)
#  index_signer_contracts_on_declined_at_not_null        (declined_at) WHERE (declined_at IS NOT NULL)
#  index_signer_contracts_on_signer_id                   (signer_id)
#  index_signer_contracts_on_signer_id_and_contract_id   (signer_id,contract_id) UNIQUE
#  index_signer_contracts_on_superseded_at_not_null      (superseded_at) WHERE (superseded_at IS NOT NULL)
#
# Foreign Keys
#
#  fk_rails_...  (contract_id => contracts.id)
#  fk_rails_...  (signer_id => signers.id)
#
class SignerContract < ApplicationRecord
  belongs_to :signer
  belongs_to :contract
  has_many :sessions, dependent: :destroy
  has_many :visual_stamps, dependent: :destroy
  has_many :paper_signatures, dependent: :destroy

  validates :signer, uniqueness: { scope: :contract_id }

  scope :awaiting,    -> { where(signed_at: nil, declined_at: nil, superseded_at: nil) }
  scope :declined,    -> { where.not(declined_at: nil) }
  scope :signed,      -> { where.not(signed_at: nil) }
  scope :superseded,  -> { where.not(superseded_at: nil) }
  # Awaiting signer contracts the signer still has to sign: those with a scan awaiting review wait for the organization.
  scope :to_sign,     -> { awaiting.where.not(id: PaperSignature.submitted.select(:signer_contract_id)) }
  scope :awaiting_paper_review, -> { awaiting.where(id: PaperSignature.submitted.select(:signer_contract_id)) }

  def signed?
    signed_at.present?
  end

  def declined?
    declined_at.present?
  end

  def superseded?
    superseded_at.present?
  end

  def awaiting?
    signed_at.nil? && declined_at.nil? && superseded_at.nil?
  end

  # The signer submitted a scan of the document signed on paper; signing another way waits until
  # they discard it.
  def paper_scan_awaiting_review?
    paper_signatures.submitted.exists?
  end

  def recipient
    signer.recipient if signer.is_a?(RecipientSigner)
  end

  # The account of the signer, nil for signers without one.
  def signing_user
    signer.user || signer.recipient&.user
  end

  # The one place where a signature becomes complete, whichever way it was made: marks it signed, counts
  # the signature request and tells the author, except the person who caused the completion.
  def complete_signature!(at: Time.current, except: signing_user)
    update_column(:signed_at, at)
    # Signed another way, e.g. in a signing app opened before a scan was submitted: the draft or the
    # scan awaiting review is no longer needed. An approved scan is not open any more.
    paper_signatures.open.find_each(&:cancel!)
    contract.record_signature_request_on_signing!(signing_user)
    contract.notify_signed!(signer: signer, except: except)
  end

  def latest_qes_visual_stamp_for(document)
    visual_stamps.qes_preparation.where(document: document).with_attached_file.order(created_at: :desc).first
  end

  def latest_signature_field_appearance_for(document)
    visual_stamps.signature_field_appearance.where(document: document).with_attached_image.order(created_at: :desc).first
  end
end
