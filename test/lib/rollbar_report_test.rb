require "test_helper"

class RollbarReportTest < ActiveSupport::TestCase
  FILTERED = RollbarReport::FILTERED_MESSAGE
  MESSAGE_ONLY = { body: { message: { body: RollbarReport::FILTERED_MESSAGE } } }.freeze

  test "a report keeps only the technical fields and the request id" do
    payload = full_payload

    assert_equal expected_data, RollbarReport.minimize!(payload)["data"]
    assert_equal "t", payload["access_token"]
  end

  test "a single trace and a plain message are reduced the same way" do
    trace = { exception: { class: "Net::SMTPFatalError", message: "550 <jan.novak@example.com> rejected" }, frames: [ { filename: "/rails/app/mailers/a.rb", lineno: 1, method: "hello", locals: { a: 1 } } ] }

    data = RollbarReport.minimize!({ "data" => { level: "error", body: { trace: trace } } })["data"]
    assert_equal({ level: "error", body: { trace: { exception: { class: "Net::SMTPFatalError", message: FILTERED }, frames: [ { filename: "/rails/app/mailers/a.rb", lineno: 1, method: "hello" } ] } } }, data)

    data = RollbarReport.minimize!({ "data" => { body: { message: { body: "jan.novak@example.com", extra: 1 } } } })["data"]
    assert_equal MESSAGE_ONLY, data
  end

  test "a report with string keys is reduced like one with symbol keys" do
    payload = JSON.parse(full_payload.to_json)

    assert_equal expected_data, RollbarReport.minimize!(payload)["data"]
  end

  test "a report of an unexpected shape is reduced, not failed" do
    payload = { "data" => { level: "error", request: "x", server: nil, body: { trace_chain: [ nil, { frames: "x", exception: "boom jan.novak@example.com" } ] } } }

    data = RollbarReport.minimize!(payload)["data"]

    assert_not_includes data.to_s, "jan.novak"
    assert_equal({ level: "error", body: { trace_chain: [ { frames: [] } ] } }, data)
    assert_equal MESSAGE_ONLY, RollbarReport.minimize!({ "data" => nil })["data"]
  end

  test "unreadable data still yields a reduced report" do
    unreadable = Class.new(Hash) { def [](*) = raise("boom") }.new

    assert_equal MESSAGE_ONLY, RollbarReport.minimize!({ "data" => unreadable })["data"]
  end

  private

  def full_payload
    entry = lambda do |klass, extra = nil|
      {
        exception: { class: klass, message: "Autogram: zmluva-novak.pdf failed", description: "Novak" },
        frames: [ { filename: "/rails/app/controllers/bundles_controller.rb", lineno: 12, colno: 5, method: "show", code: "raise secret", locals: { email: "jan.novak@example.com" } } ],
        extra: extra
      }.compact
    end

    {
      "access_token" => "t",
      "data" => {
        environment: "production", level: "error", timestamp: 1_764_000_000, uuid: "item-1", language: "ruby", framework: "Rails: 8.1.4.1",
        notifier: { name: "rollbar-gem", version: "3.8.0", configured_options: { a: 1 }, diagnostic: { original_message: "jan.novak@example.com" } },
        attributes: [ { key: "is_uncaught", value: "true" } ],
        context: "bundles#show",
        server: { host: "web-1", root: "/rails", pid: 7, branch: "main", code_version: "abc123", extra: "x" },
        person: { id: 1, email: "jan.novak@example.com" },
        custom: { note: "Novak" },
        future_field: "Novak",
        request: {
          url: "https://agp.example/bundles/2f1c0b7e-1111-2222-3333-444455556666", method: "POST", request_id: "req-1",
          headers: { "User-Agent" => "Mozilla" }, user_ip: "203.0.113.7", params: { controller: "bundles", action: "show" }
        },
        body: {
          trace_chain: [
            entry.call("RuntimeError", { job: "NotificationMailer", action: "signature_request", params: "***", arguments: [ "jan.novak@example.com" ] }),
            entry.call("ActiveRecord::RecordNotUnique")
          ]
        }
      }
    }
  end

  def expected_data
    frames = [ { filename: "/rails/app/controllers/bundles_controller.rb", lineno: 12, colno: 5, method: "show" } ]
    {
      environment: "production", level: "error", timestamp: 1_764_000_000, uuid: "item-1", language: "ruby", framework: "Rails: 8.1.4.1",
      notifier: { name: "rollbar-gem", version: "3.8.0" },
      attributes: [ { key: "is_uncaught", value: "true" } ],
      context: "bundles#show",
      server: { host: "web-1", root: "/rails", pid: 7, branch: "main", code_version: "abc123" },
      request: { method: "POST", request_id: "req-1" },
      body: {
        trace_chain: [
          { exception: { class: "RuntimeError", message: FILTERED }, frames: frames, extra: { job: "NotificationMailer", action: "signature_request" } },
          { exception: { class: "ActiveRecord::RecordNotUnique", message: FILTERED }, frames: frames }
        ]
      }
    }
  end
end
