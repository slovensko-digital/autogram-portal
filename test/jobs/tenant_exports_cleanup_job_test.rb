require "test_helper"

class TenantExportsCleanupJobTest < ActiveJob::TestCase
  def ready_export(expires_at:)
    export = TenantExport.create!(tenant: tenants(:one), status: :ready, expires_at: expires_at)
    export.parts.attach(io: StringIO.new("zip"), filename: "part-1.zip", content_type: "application/zip")
    export.overview.attach(io: StringIO.new("csv"), filename: "overview.csv", content_type: "text/csv")
    export
  end

  test "purges the files of exports past their expiry and marks them expired" do
    export = ready_export(expires_at: 1.minute.ago)

    TenantExportsCleanupJob.perform_now

    export.reload
    assert export.expired?
    assert_not export.parts.attached?
    assert_not export.overview.attached?
  end

  test "keeps exports that have not expired yet" do
    export = ready_export(expires_at: 1.hour.from_now)

    TenantExportsCleanupJob.perform_now

    export.reload
    assert export.ready?
    assert export.parts.attached?
  end

  test "runs every hour" do
    entry = Rails.application.config.good_job.cron[:delete_expired_tenant_exports]

    assert_equal "TenantExportsCleanupJob", entry[:class]
    assert_equal "every hour", entry[:cron]
  end
end
