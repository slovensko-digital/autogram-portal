# An export of all documents of a tenant as ZIP parts (see issue #496). A tenant has at most one export in
# progress, enforced by a unique partial index.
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
  # Until the hourly cleanup marks it expired, a ready export past expires_at is no longer offered.
  scope :downloadable, -> { ready.where("expires_at > ?", Time.current) }

  # Size of a ZIP part in bytes; TENANT_EXPORT_PART_MB that is not a positive whole number counts as unset.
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

  # Whether a TenantExportJob for this export still waits (e.g. behind the limit of one export packed at a time) or
  # runs. GoodJob keeps its jobs in the same database, with the export as a GlobalID among their arguments.
  def job_unfinished?
    GoodJob::Job.unfinished.job_class(TenantExportJob.name)
      .where("serialized_params -> 'arguments' @> ?::jsonb", [ { "_aj_globalid" => to_global_id.to_s } ].to_json)
      .exists?
  end

  # Marks the export failed first, so it stops blocking a new export even when deleting its files fails too (e.g. in
  # the storage outage that failed it), then leaves deleting the files to jobs and tells the owner who requested it.
  # An export that is no longer in progress in the database (its job finished it meanwhile) is left alone.
  def fail!
    return false if TenantExport.in_progress.where(id: id).update_all(status: "failed", updated_at: Time.current).zero?

    reload # forgets the attachment changes of a part that could not be saved
    begin
      parts.purge_later
      overview.purge_later
    rescue StandardError => error
      Rails.error.report(error)
    end
    notify_requester(:failed)
    true
  end

  # E-mails the owner who requested the export (+mail+ is :ready or :failed), unless their account was deleted while
  # the export was packed. A mail that cannot be queued is only reported: the export itself is done.
  def notify_requester(mail)
    reload
    TenantExportMailer.with(export: self).public_send(mail).deliver_later if requested_by
  rescue StandardError => error
    Rails.error.report(error)
  end

  # Detaches the files at once and leaves deleting them from the storage to jobs, so a request that expires the
  # previous export does not wait on deleting its parts.
  def expire!
    parts.purge_later
    overview.purge_later
    update!(status: :expired)
  end

  # The parts end after the contracts in +part_last_contract_ids+, so a contract belongs to the first part whose
  # last contract is not smaller than it.
  def part_number_for(contract_id)
    1 + part_last_contract_ids.count { |last_id| last_id < contract_id }
  end
end
