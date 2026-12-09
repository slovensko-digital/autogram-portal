require "test_helper"
require_relative "../support/tenant_export_helper"

class TenantExportsTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  include Devise::Test::IntegrationHelpers
  include TenantExportHelper

  PART_NAME = "autogram-portal-export-2026-12-09-cast-01.zip".freeze

  setup do
    @queue_adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :test

    @owner = users(:one)
    @owner.update_columns(confirmed_at: Time.current)
    @tenant = tenants(:one)
    @tenant.update_columns(plan: "pro")
  end

  teardown do
    ActiveJob::Base.queue_adapter = @queue_adapter
  end

  test "an owner requests an export and the job is enqueued" do
    sign_in @owner

    assert_difference -> { @tenant.exports.count }, 1 do
      post tenant_exports_path
    end

    export = @tenant.exports.sole
    assert export.pending?
    assert_equal @owner, export.requested_by
    assert_enqueued_with(job: TenantExportJob, args: [ export ])
    assert_redirected_to edit_user_registration_path(anchor: "organization")
    assert_equal I18n.t("tenants.exports.create.success"), flash[:notice]

    event = ActivityEvent.tenant_export_requested.sole
    assert_equal [ @tenant.id, "pro", "web", @tenant.storage_bytes ], [ event.tenant_id, event.plan, event.channel, event.byte_size ]
  end

  test "a second request while an export is prepared is refused" do
    sign_in @owner

    post tenant_exports_path
    post tenant_exports_path

    assert_equal 1, @tenant.exports.count
    assert_enqueued_jobs 1, only: TenantExportJob
    assert_redirected_to edit_user_registration_path(anchor: "organization")
    assert_equal I18n.t("tenants.exports.create.in_progress"), flash[:alert]

    @tenant.exports.sole.update!(status: :processing)
    post tenant_exports_path

    assert_equal 1, @tenant.exports.count
    assert_equal I18n.t("tenants.exports.create.in_progress"), flash[:alert]
  end

  test "an export whose job cannot be queued is not left pending" do
    { RuntimeError => -> { raise "queue down" }, ActiveJob::EnqueueError => -> { false } }.each do |error, enqueue|
      TenantExportJob.singleton_class.define_method(:perform_later) { |*| enqueue.call }
      sign_in @owner # a request that raised has set no session cookie

      assert_raises(error) { post tenant_exports_path }

      assert_not @tenant.exports.exists?
    ensure
      TenantExportJob.singleton_class.remove_method(:perform_later)
    end
  end

  test "a request whose previous export cannot be expired leaves both exports as they were" do
    previous = ready_export(expires_at: 1.minute.ago)
    TenantExport.alias_method(:original_expire!, :expire!)
    TenantExport.define_method(:expire!) { raise "storage down" }
    sign_in @owner

    assert_raises(RuntimeError) { post tenant_exports_path }

    assert_equal [ previous ], @tenant.exports.to_a
    assert previous.reload.ready?
    assert previous.parts.attached?
    assert_no_enqueued_jobs only: TenantExportJob
  ensure
    TenantExport.alias_method(:expire!, :original_expire!)
    TenantExport.remove_method(:original_expire!)
  end

  test "a request while an export can be downloaded is refused" do
    previous = ready_export
    sign_in @owner

    assert_no_difference -> { TenantExport.count } do
      post tenant_exports_path
    end

    assert_redirected_to edit_user_registration_path(anchor: "organization")
    assert_equal I18n.t("tenants.exports.create.ready_exists"), flash[:alert]
    assert previous.reload.ready?
    assert previous.parts.attached?
    assert_no_enqueued_jobs only: TenantExportJob
    assert_not ActivityEvent.tenant_export_requested.exists?
  end

  test "a new export deletes the files of a previous one past its download time" do
    previous = ready_export(expires_at: 1.minute.ago)
    blobs = [ previous.parts.first.blob, previous.overview.blob ]
    sign_in @owner

    post tenant_exports_path

    previous.reload
    assert previous.expired?
    assert_not previous.parts.attached?
    assert_not previous.overview.attached?
    blobs.each { |blob| assert_enqueued_with(job: ActiveStorage::PurgeJob, args: [ blob ]) }
    assert @tenant.exports.pending.exists?
  end

  test "an owner deletes the export and can then request a new one" do
    export = ready_export
    blobs = [ export.parts.first.blob, export.overview.blob ]
    sign_in @owner

    delete tenant_export_path(export)

    assert_redirected_to edit_user_registration_path(anchor: "organization")
    assert_equal I18n.t("tenants.exports.destroy.success"), flash[:notice]
    export.reload
    assert export.expired?
    assert_not export.parts.attached?
    assert_not export.overview.attached?
    blobs.each { |blob| assert_enqueued_with(job: ActiveStorage::PurgeJob, args: [ blob ]) }
    event = ActivityEvent.tenant_export_deleted.sole
    assert_equal [ @tenant.id, "pro", "web" ], [ event.tenant_id, event.plan, event.channel ]

    assert_difference -> { @tenant.exports.pending.count }, 1 do
      post tenant_exports_path
    end
  end

  test "only a ready export of the organization can be deleted" do
    preparing = @tenant.exports.create!(requested_by: @owner)
    foreign = ready_export(tenant: tenants(:two))
    deleted = ready_export
    deleted.expire!
    sign_in @owner

    [ preparing, foreign, deleted ].each do |export|
      delete tenant_export_path(export)
      assert_response :not_found
    end
    assert preparing.reload.pending?
    assert foreign.reload.ready?
    assert_not ActivityEvent.tenant_export_deleted.exists?
  end

  test "a member who is not the owner cannot request or download" do
    member = users(:two)
    member.update_columns(confirmed_at: Time.current)
    accept_policies!(member)
    @tenant.memberships.create!(user: member)
    export = ready_export
    sign_in member
    post tenant_selection_path(tenant_id: @tenant.id)

    assert_no_difference -> { TenantExport.count } do
      post tenant_exports_path
    end
    assert_equal member, controller.current_user
    assert_redirected_to edit_user_registration_path(anchor: "organization")
    assert_equal I18n.t("tenants.alerts.owner_required"), flash[:alert]
    assert_no_enqueued_jobs only: TenantExportJob

    get download_tenant_export_path(export, attachment_id: export.parts.first.id)

    assert_equal member, controller.current_user
    assert_redirected_to edit_user_registration_path(anchor: "organization")
    assert_equal I18n.t("tenants.alerts.owner_required"), flash[:alert]

    delete tenant_export_path(export)

    assert_equal member, controller.current_user
    assert_redirected_to edit_user_registration_path(anchor: "organization")
    assert_equal I18n.t("tenants.alerts.owner_required"), flash[:alert]
    assert export.reload.ready?

    get edit_user_registration_path
    assert_select "form[action='#{tenant_exports_path}']", count: 0
    assert_select "a[href^='#{tenant_exports_path}']", count: 0
  end

  test "a Basic organization that never had PRO cannot request an export" do
    @tenant.update_columns(plan: "basic", plan_changed_at: nil)
    sign_in @owner

    assert_no_difference -> { TenantExport.count } do
      post tenant_exports_path
    end
    assert_redirected_to edit_user_registration_path(anchor: "organization")
    assert_equal I18n.t("tenants.alerts.owner_required"), flash[:alert]
    assert_no_enqueued_jobs only: TenantExportJob

    get edit_user_registration_path
    assert_response :success
    assert_select "form[action='#{tenant_exports_path}']", count: 0
  end

  test "a download redirects to an expiring storage URL" do
    export = ready_export
    sign_in @owner

    get download_tenant_export_path(export, attachment_id: export.parts.first.id)

    assert_response :redirect
    location = response.location
    assert_includes location, "/rails/active_storage/disk/"
    assert_includes location, PART_NAME
    event = ActivityEvent.tenant_export_downloaded.sole
    assert_equal [ @tenant.id, "pro", "web", export.parts.first.byte_size ], [ event.tenant_id, event.plan, event.channel, event.byte_size ]

    get location
    assert_response :success
    assert_equal "zip part", response.body
    assert_match(/\Aattachment;/, response.headers["Content-Disposition"])

    travel 6.minutes do
      get location
      assert_response :not_found
    end

    get download_tenant_export_path(export, attachment_id: export.overview_attachment.id)
    assert_includes response.location, "prehlad.csv"
  end

  test "the log does not show the signed storage URL a download redirects to" do
    export = ready_export
    presigned = "https://bucket.s3.eu-central-1.amazonaws.com/key?X-Amz-Credential=AKIA&X-Amz-Expires=300&X-Amz-Signature=abc123"
    ActiveStorage::Blob.alias_method(:original_url, :url)
    ActiveStorage::Blob.define_method(:url) { |**| presigned }
    logged = []
    subscriber = ActiveSupport::Notifications.subscribe("redirect_to.action_controller") { |event| logged << event.payload[:location] }
    sign_in @owner

    get download_tenant_export_path(export, attachment_id: export.parts.first.id)

    assert_redirected_to presigned
    assert_equal [ "[FILTERED]" ], logged
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber)
    ActiveStorage::Blob.alias_method(:url, :original_url)
    ActiveStorage::Blob.remove_method(:original_url)
  end

  test "an expired export or another export's file cannot be downloaded" do
    past = ready_export(expires_at: 1.minute.ago)
    current = ready_export
    foreign = ready_export(tenant: tenants(:two))
    sign_in @owner

    get download_tenant_export_path(past, attachment_id: past.parts.first.id)
    assert_response :not_found

    get download_tenant_export_path(current, attachment_id: past.parts.first.id)
    assert_response :not_found

    get download_tenant_export_path(foreign, attachment_id: foreign.parts.first.id)
    assert_response :not_found

    get download_tenant_export_path(current, attachment_id: current.parts.first.id)
    assert_response :redirect
  end

  test "the settings show the estimate, the progress and the ready parts" do
    ENV["TENANT_EXPORT_PART_MB"] = "1"
    export_contract("velka.pdf", "%PDF-1.4 #{'x' * 1.5.megabytes}", tenant: @tenant)
    storage = @tenant.storage_bytes
    sign_in @owner

    get edit_user_registration_path

    assert_response :success
    assert_includes response.body, I18n.t("tenants.export.estimate", size: human_size(storage), count: 2)
    assert_select "form[action='#{tenant_exports_path}'] button", text: I18n.t("tenants.export.request")

    export = @tenant.exports.create!(requested_by: @owner)
    get edit_user_registration_path

    assert_includes response.body, I18n.t("tenants.export.in_progress")
    assert_select "form[action='#{tenant_exports_path}']", count: 0

    export.update!(status: :ready, finished_at: Time.current, expires_at: 2.days.from_now)
    attach_files(export)
    part = export.parts.first
    get edit_user_registration_path

    assert_select "a[href='#{download_tenant_export_path(export, attachment_id: part.id)}']"
    assert_select "a[href='#{download_tenant_export_path(export, attachment_id: export.overview_attachment.id)}']"
    assert_includes response.body, PART_NAME
    assert_includes response.body, human_size(part.byte_size)
    assert_includes response.body, I18n.t("tenants.export.available_until", time: export.expires_at.in_time_zone("Europe/Bratislava").strftime("%-d. %-m. %Y %H:%M"))
    assert_select "form[action='#{tenant_exports_path}']", count: 0
    assert_select "form[action='#{tenant_export_path(export)}'] button", text: I18n.t("tenants.export.delete")
    assert_includes response.body, I18n.t("tenants.export.delete_hint")

    export.update!(status: :failed)
    get edit_user_registration_path

    assert_includes response.body, I18n.t("tenants.export.failed")
    assert_select "a[href^='#{tenant_exports_path}']", count: 0
    assert_select "form[action='#{tenant_exports_path}']", count: 1
    assert_select "form[action='#{tenant_export_path(export)}']", count: 0
  ensure
    ENV.delete("TENANT_EXPORT_PART_MB")
  end

  test "the settings render with an invalid part size" do
    ENV["TENANT_EXPORT_PART_MB"] = "0"
    sign_in @owner

    get edit_user_registration_path

    assert_response :success
    assert_select "form[action='#{tenant_exports_path}']"
  ensure
    ENV.delete("TENANT_EXPORT_PART_MB")
  end

  private

  def ready_export(tenant: @tenant, expires_at: 1.day.from_now)
    export = tenant.exports.create!(status: :ready, requested_by: @owner, finished_at: 1.hour.ago, expires_at: expires_at)
    attach_files(export)
    export
  end

  def attach_files(export)
    export.parts.attach(io: StringIO.new("zip part"), filename: PART_NAME, content_type: "application/zip")
    export.overview.attach(io: StringIO.new("csv"), filename: "prehlad.csv", content_type: "text/csv")
  end

  def human_size(bytes)
    ActiveSupport::NumberHelper.number_to_human_size(bytes, locale: :sk)
  end

  def accept_policies!(user)
    PolicyVersions.current.each do |policy_type, version|
      user.policy_consents.create!(policy_type: policy_type, policy_version: version, source: "email_signup", accepted_at: Time.current)
    end
  end
end
