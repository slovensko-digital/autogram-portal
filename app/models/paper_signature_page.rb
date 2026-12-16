# == Schema Information
#
# Table name: paper_signature_pages
#
#  id                 :bigint           not null, primary key
#  position           :integer          not null
#  created_at         :datetime         not null
#  updated_at         :datetime         not null
#  paper_signature_id :bigint           not null
#
# Indexes
#
#  index_paper_signature_pages_on_paper_signature_id  (paper_signature_id)
#
# Foreign Keys
#
#  fk_rails_...  (paper_signature_id => paper_signatures.id)
class PaperSignaturePage < ApplicationRecord
  belongs_to :paper_signature
  has_one_attached :file

  def image?
    PaperScan::IMAGE_TYPES.include?(file.content_type)
  end
end
