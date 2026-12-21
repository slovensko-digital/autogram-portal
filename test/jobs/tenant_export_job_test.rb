require "test_helper"
require "support/tenant_export_helper"

class TenantExportJobTest < ActiveJob::TestCase
  include ActionMailer::TestHelper
  include TenantExportHelper

  setup do
    @tenant = build_export_tenant[:tenant]
    @export = TenantExport.create!(tenant: @tenant, requested_by: users(:one))
  end

  test "marks the export ready, keeps it 2 days and e-mails the owner who requested it" do
    assert_emails 1 do
      TenantExportJob.perform_now(@export)
    end

    @export.reload
    assert @export.ready?
    assert @export.started_at
    assert_equal @export.finished_at + TenantExport::RETENTION, @export.expires_at
    assert @export.parts.attached?

    mail = ActionMailer::Base.deliveries.last
    assert_equal [ users(:one).email ], mail.to
    assert_includes mail.text_part.body.decoded, Rails.application.routes.url_helpers.edit_user_registration_url(anchor: "organization", **ActionMailer::Base.default_url_options)
  end

  test "marks a failed export failed, purges its parts, reports the error and tells the owner" do
    failing = Class.new(TenantExportJob) do
      def self.name = "FailingTenantExportJob"

      private

      def pack(export)
        export.parts.attach(io: StringIO.new("part"), filename: "part.zip", content_type: "application/zip")
        raise "boom"
      end
    end

    assert_emails 1 do
      assert_error_reported(RuntimeError) { failing.perform_now(@export) }
    end

    @export.reload
    assert @export.failed?
    assert_not @export.parts.attached?
    assert_equal I18n.t("tenant_export_mailer.failed.subject", locale: :sk), ActionMailer::Base.deliveries.last.subject
  end

  test "marks the export failed and tells the owner even when deleting its files fails too" do
    failing = Class.new(TenantExportJob) do
      def self.name = "StorageDownTenantExportJob"

      private

      def pack(export)
        export.parts.attach(io: StringIO.new("part"), filename: "part.zip", content_type: "application/zip")
        raise "storage down"
      end
    end
    service = ActiveStorage::Blob.service
    service.define_singleton_method(:delete) { |*| raise "storage down" }

    assert_emails 1 do
      assert_error_reported(RuntimeError) { failing.perform_now(@export) }
    end

    assert @export.reload.failed?
  ensure
    service.singleton_class.remove_method(:delete)
  end

  test "marks the export failed and tells the owner when the retries after interrupted workers run out" do
    job = TenantExportJob.new(@export)
    job.exception_executions = { [ GoodJob::InterruptError ].to_s => 9 }
    GoodJob::CurrentThread.job = GoodJob::Job.new(active_job_id: job.job_id)
    GoodJob::CurrentThread.execution_interrupted = Time.current

    assert_emails 1 do
      assert_raises(GoodJob::InterruptError) { job.perform_now }
    end

    assert @export.reload.failed?
    assert_equal I18n.t("tenant_export_mailer.failed.subject", locale: :sk), ActionMailer::Base.deliveries.last.subject
  ensure
    GoodJob::CurrentThread.execution_interrupted = nil
    GoodJob::CurrentThread.job = nil
  end

  test "finishes without an e-mail when the requesting user was deleted" do
    @export.update!(requested_by: nil)

    assert_no_emails { TenantExportJob.perform_now(@export) }

    assert @export.reload.ready?
  end

  test "queues no e-mail when the requesting user is deleted while the export is packed" do
    adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :test
    user = User.create!(email: "odchadzajuci@example.com")
    @export.update!(requested_by: user)
    deleting = Class.new(TenantExportJob) do
      def self.name = "UserDeletingTenantExportJob"

      private

      def pack(export)
        super
        export.requested_by.destroy!
      end
    end

    assert_no_enqueued_emails do
      assert_no_error_reported { deleting.perform_now(@export) }
    end

    assert @export.reload.ready?
    assert_nil @export.requested_by_id
  ensure
    ActiveJob::Base.queue_adapter = adapter
  end

  test "leaves an expired or ready export alone" do
    @export.update!(status: :ready)
    assert_no_emails { TenantExportJob.perform_now(@export) }
    assert @export.reload.ready?
    assert_nil @export.started_at

    @export.update!(status: :expired)
    TenantExportJob.perform_now(@export)
    assert @export.reload.expired?
  end

  test "keeps the start of an earlier attempt when resumed" do
    started = 1.hour.ago.change(usec: 0)
    @export.update!(status: :processing, started_at: started)

    TenantExportJob.perform_now(@export)

    assert_equal started, @export.reload.started_at
  end

  test "keeps a finished export and reports the error when its e-mail cannot be queued" do
    TenantExportMailer.singleton_class.alias_method(:original_with, :with)
    TenantExportMailer.singleton_class.define_method(:with) { |**| raise "queue down" }

    assert_error_reported(RuntimeError) { TenantExportJob.perform_now(@export) }

    @export.reload
    assert @export.ready?
    assert @export.parts.attached?
  ensure
    TenantExportMailer.singleton_class.alias_method(:with, :original_with)
    TenantExportMailer.singleton_class.remove_method(:original_with)
  end

  test "allows one export to be packed at a time" do
    rule = TenantExportJob.good_job_concurrency_rules.first
    assert_equal "tenant_export", rule.label
    assert_equal 1, rule.perform_limit
  end

  test "retries after an interrupted worker without failing or purging the export" do
    adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :test # on the base class, so TenantExportJob keeps inheriting it afterwards
    job = TenantExportJob.new(@export)
    GoodJob::CurrentThread.job = GoodJob::Job.new(active_job_id: job.job_id)
    GoodJob::CurrentThread.execution_interrupted = Time.current
    assert_no_error_reported { job.perform_now }

    assert_equal [ TenantExportJob ], TenantExportJob.queue_adapter.enqueued_jobs.map { |enqueued| enqueued[:job] }

    @export.reload
    assert @export.pending?
    assert_not @export.failed?
  ensure
    GoodJob::CurrentThread.execution_interrupted = nil
    GoodJob::CurrentThread.job = nil
    ActiveJob::Base.queue_adapter = adapter
  end
end
