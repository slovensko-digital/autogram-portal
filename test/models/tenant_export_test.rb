require "test_helper"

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
class TenantExportTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  test "a tenant has at most one export in progress" do
    tenant = tenants(:one)
    tenant.exports.create!(requested_by: users(:one))
    assert_raises(ActiveRecord::RecordNotUnique) do
      TenantExport.transaction(requires_new: true) { tenant.exports.create!(requested_by: users(:one)) }
    end
    tenant.exports.first.update!(status: :ready)
    assert tenant.exports.create!(requested_by: users(:one)).pending?
  end

  test "the part size is 500 MB unless TENANT_EXPORT_PART_MB sets it" do
    assert_equal 500.megabytes, TenantExport.part_size
    ENV["TENANT_EXPORT_PART_MB"] = "2"
    assert_equal 2.megabytes, TenantExport.part_size
  ensure
    ENV.delete("TENANT_EXPORT_PART_MB")
  end

  test "an invalid or non-positive TENANT_EXPORT_PART_MB falls back to 500 MB" do
    [ "0", "-5", "abc", "1.5" ].each do |value|
      ENV["TENANT_EXPORT_PART_MB"] = value
      assert_equal 500.megabytes, TenantExport.part_size, value
    end
  ensure
    ENV.delete("TENANT_EXPORT_PART_MB")
  end

  test "the part of a contract follows the last contracts of the finished parts" do
    export = TenantExport.new(part_last_contract_ids: [ 10, 25 ])
    assert_equal 1, export.part_number_for(3)
    assert_equal 1, export.part_number_for(10)
    assert_equal 2, export.part_number_for(11)
    assert_equal 3, export.part_number_for(40)
  end

  test "in_progress and due_for_expiry select the matching exports" do
    tenant = tenants(:one)
    due = tenant.exports.create!(status: :ready, expires_at: 1.minute.ago)
    tenant.exports.create!(status: :ready, expires_at: 1.day.from_now)
    pending = tenant.exports.create!
    assert_equal [ due ], TenantExport.due_for_expiry.to_a
    assert_equal [ pending ], TenantExport.in_progress.to_a
  end

  test "an export can be downloaded while it is ready and has not expired" do
    tenant = tenants(:one)
    current = tenant.exports.create!(status: :ready, expires_at: 1.day.from_now)
    past = tenant.exports.create!(status: :ready, expires_at: 1.minute.ago)
    failed = tenant.exports.create!(status: :failed, expires_at: 1.day.from_now)

    assert_equal [ current ], TenantExport.downloadable.to_a
    assert current.downloadable?
    assert_not past.downloadable?
    assert_not failed.downloadable?
    assert_not tenant.exports.create!.downloadable?
  end

  test "expire! detaches the files at once, leaves deleting them to a job and marks the export expired" do
    previous_adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :test
    export = tenants(:one).exports.create!(status: :ready)
    export.parts.attach(io: StringIO.new("zip"), filename: "part-1.zip", content_type: "application/zip")
    export.overview.attach(io: StringIO.new("csv"), filename: "overview.csv", content_type: "text/csv")
    blobs = [ export.parts.first.blob, export.overview.blob ]

    assert_enqueued_jobs 2, only: ActiveStorage::PurgeJob do
      export.expire!
    end

    export.reload
    assert export.expired?
    assert_not export.parts.attached?
    assert_not export.overview.attached?
    blobs.each { |blob| assert_enqueued_with(job: ActiveStorage::PurgeJob, args: [ blob ]) }
  ensure
    ActiveJob::Base.queue_adapter = previous_adapter
  end
end
