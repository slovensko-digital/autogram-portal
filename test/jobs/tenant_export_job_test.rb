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

  test "finishes without an e-mail when the requesting user was deleted" do
    @export.update!(requested_by: nil)

    assert_no_emails { TenantExportJob.perform_now(@export) }

    assert @export.reload.ready?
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

  test "packs one export at a time and resumes after an interrupted worker" do
    rule = TenantExportJob.good_job_concurrency_rules.first
    assert_equal 1, rule.instance_variable_get(:@perform_limit)
    assert_includes TenantExportJob.ancestors, GoodJob::ActiveJobExtensions::InterruptErrors
  end
end
