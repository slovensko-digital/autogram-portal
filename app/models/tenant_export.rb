# == Schema Information
#
# Table name: tenant_exports
#
#  id                     :bigint           not null, primary key
#  byte_size              :bigint
#  contracts_count        :integer
#  expires_at             :datetime
#  files_count            :integer
#  finished_at            :datetime
#  missing_files          :jsonb            not null
#  part_last_contract_ids :bigint           default([]), not null, is an Array
#  started_at             :datetime
#  status                 :string           default("pending"), not null
#  created_at             :datetime         not null
#  updated_at             :datetime         not null
#  packed_contract_id     :bigint
#  requested_by_id        :bigint
#  tenant_id              :bigint           not null
#
# Indexes
#
#  index_tenant_exports_on_requested_by_id          (requested_by_id)
#  index_tenant_exports_on_status_and_expires_at    (status,expires_at)
#  index_tenant_exports_on_tenant_id                (tenant_id)
#  index_tenant_exports_one_in_progress_per_tenant  (tenant_id) UNIQUE WHERE ((status)::text = ANY ((ARRAY['pending'::character varying, 'processing'::character varying])::text[]))
#
# Foreign Keys
#
#  fk_rails_...  (requested_by_id => users.id) ON DELETE => nullify
#  fk_rails_...  (tenant_id => tenants.id)
#
class TenantExport < ApplicationRecord
  RETENTION = 2.days
  DEFAULT_PART_MB = 500

  belongs_to :tenant
  belongs_to :requested_by, class_name: "User", optional: true

  enum :status, { pending: "pending", processing: "processing", ready: "ready", failed: "failed", expired: "expired" },
       validate: true

  has_many_attached :parts
  has_one_attached :overview

  scope :in_progress, -> { where(status: [ :pending, :processing ]) }
  scope :due_for_expiry, -> { ready.where(expires_at: ..Time.current) }
  scope :downloadable, -> { ready.where("expires_at > ?", Time.current) }

  def self.part_size
    megabytes = Integer(ENV["TENANT_EXPORT_PART_MB"].to_s, exception: false)
    (megabytes&.positive? ? megabytes : DEFAULT_PART_MB).megabytes
  end

  def downloadable?
    ready? && expires_at.present? && expires_at.future?
  end

  def in_progress?
    pending? || processing?
  end

  # Finds the export's unfinished job in good_jobs by its GlobalID.
  def job_unfinished?
    GoodJob::Job.unfinished.job_class(TenantExportJob.name)
      .where("serialized_params -> 'arguments' @> ?::jsonb", [ { "_aj_globalid" => to_global_id.to_s } ].to_json)
      .exists?
  end

  # Marked failed before deleting files, so it stops blocking a new export even when deleting fails.
  def fail!
    return false if TenantExport.in_progress.where(id: id).update_all(status: "failed", updated_at: Time.current).zero?

    reload
    begin
      parts.purge_later
      overview.purge_later
    rescue StandardError => error
      Rails.error.report(error)
    end
    notify_requester(:failed)
    true
  end

  def notify_requester(mail)
    reload
    TenantExportMailer.with(export: self).public_send(mail).deliver_later if requested_by
  rescue StandardError => error
    Rails.error.report(error)
  end

  def expire!
    parts.purge_later
    overview.purge_later
    update!(status: :expired)
  end

  def part_number_for(contract_id)
    1 + part_last_contract_ids.count { |last_id| last_id < contract_id }
  end
end
