require "test_helper"

class TenantExportMailerTest < ActionMailer::TestCase
  setup do
    @user = users(:one)
    @tenant = Tenant.create!(name: "Export s.r.o.", plan: :pro)
    @export = TenantExport.create!(tenant: @tenant, requested_by: @user, status: :ready, expires_at: 2.days.from_now)
  end

  test "the ready e-mail is in the language of the owner and names the organization" do
    @user.update_columns(locale: "sk")
    mail = TenantExportMailer.with(export: @export).ready
    assert_equal [ @user.email ], mail.to
    assert_equal "Export dokumentov je pripravený", mail.subject
    assert_includes mail.text_part.body.decoded, "Export s.r.o."
    assert_includes mail.text_part.body.decoded, "/users/edit#organization"

    @user.update_columns(locale: "en")
    mail = TenantExportMailer.with(export: @export).ready
    assert_equal I18n.t("tenant_export_mailer.ready.subject", locale: :en), mail.subject
    assert_equal "Your document export is ready", mail.subject
    assert_not_equal "Export dokumentov je pripravený", mail.subject
    assert_includes mail.html_part.body.decoded, "Export s.r.o."
  end

  test "the ready e-mail shows until when the export can be downloaded in Bratislava time" do
    @export.update!(expires_at: Time.utc(2026, 12, 11, 23, 30))
    mail = TenantExportMailer.with(export: @export).ready

    assert_includes mail.text_part.body.decoded, "12. 12. 2026 00:30"
    assert_includes mail.html_part.body.decoded, "12. 12. 2026 00:30"
  end

  test "no e-mail goes out when the owner who requested the export was deleted" do
    @export.update!(requested_by: nil)

    assert_no_emails do
      TenantExportMailer.with(export: @export).ready.deliver_now
      TenantExportMailer.with(export: @export).failed.deliver_now
    end
  end

  test "the failed e-mail names the organization and links to the settings" do
    mail = TenantExportMailer.with(export: @export).failed
    assert_equal "Export dokumentov sa nepodaril", mail.subject
    assert_includes mail.text_part.body.decoded, "Export s.r.o."
    assert_includes mail.text_part.body.decoded, "#organization"
  end
end
