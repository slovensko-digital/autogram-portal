require "test_helper"

class TenantExportsCleanupJobTest < ActiveJob::TestCase
  include ActionMailer::TestHelper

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

  test "fails an export in progress whose job is gone, deletes its files and tells the owner" do
    export = TenantExport.create!(tenant: tenants(:one), requested_by: users(:one), status: :processing)
    export.parts.attach(io: StringIO.new("zip"), filename: "part-1.zip", content_type: "application/zip")

    assert_emails 1 do
      TenantExportsCleanupJob.perform_now
    end

    export.reload
    assert export.failed?
    assert_not export.parts.attached?
    assert_equal I18n.t("tenant_export_mailer.failed.subject", locale: :sk), ActionMailer::Base.deliveries.last.subject
  end

  test "fails an export whose job was discarded" do
    export = TenantExport.create!(tenant: tenants(:one), requested_by: users(:one))
    TenantExportJob.set(wait: 1.hour).perform_later(export)
    GoodJob::Job.where(job_class: "TenantExportJob").update_all(finished_at: Time.current, error: "discarded")

    TenantExportsCleanupJob.perform_now

    assert export.reload.failed?
  end

  test "leaves an export alone while its job waits or runs" do
    pending = TenantExport.create!(tenant: tenants(:one), requested_by: users(:one))
    processing = TenantExport.create!(tenant: tenants(:two), requested_by: users(:two), status: :processing)
    [ pending, processing ].each { |export| TenantExportJob.set(wait: 1.hour).perform_later(export) }

    assert_no_emails do
      TenantExportsCleanupJob.perform_now
    end

    assert pending.reload.pending?
    assert processing.reload.processing?
  end

  test "leaves alone an export whose job finished it after the cleanup loaded it" do
    export = TenantExport.create!(tenant: tenants(:one), requested_by: users(:one), status: :processing)
    export.parts.attach(io: StringIO.new("zip"), filename: "part-1.zip", content_type: "application/zip")
    TenantExport.alias_method(:original_job_unfinished?, :job_unfinished?)
    TenantExport.define_method(:job_unfinished?) do
      TenantExport.where(id: id).update_all(status: "ready", expires_at: 2.days.from_now) # the job finishes just now
      false
    end

    assert_no_emails { TenantExportsCleanupJob.perform_now }

    export.reload
    assert export.ready?
    assert export.parts.attached?
  ensure
    TenantExport.alias_method(:job_unfinished?, :original_job_unfinished?)
    TenantExport.remove_method(:original_job_unfinished?)
  end

  test "an export that cannot be cleaned up is reported and does not stop the others" do
    broken = TenantExport.create!(tenant: tenants(:one), status: :processing)
    orphan = TenantExport.create!(tenant: tenants(:two), status: :processing)
    expired = ready_export(expires_at: 1.minute.ago)
    TenantExport.alias_method(:original_fail!, :fail!)
    TenantExport.define_method(:fail!) { id == broken.id ? raise("storage down") : original_fail! }

    assert_error_reported(RuntimeError) { TenantExportsCleanupJob.perform_now }

    assert broken.reload.processing?
    assert orphan.reload.failed?
    assert expired.reload.expired?
  ensure
    TenantExport.alias_method(:fail!, :original_fail!)
    TenantExport.remove_method(:original_fail!)
  end

  test "runs every hour" do
    entry = Rails.application.config.good_job.cron[:delete_expired_tenant_exports]

    assert_equal "TenantExportsCleanupJob", entry[:class]
    assert_equal "every hour", entry[:cron]
  end
end
