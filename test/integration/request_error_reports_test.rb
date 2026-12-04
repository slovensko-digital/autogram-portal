require "test_helper"

# What errors send to Rollbar (config/initializers/rollbar.rb, RollbarReport).
class RequestErrorReportsTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  class FailingController < ActionController::Base
    def show = raise("boom")
  end

  class FailingWithCauseController < ActionController::Base
    def show
      raise ActiveRecord::RecordNotUnique, "PG::UniqueViolation: DETAIL: Key (email)=(jan.novak@example.com) already exists."
    rescue ActiveRecord::RecordNotUnique
      raise "Autogram: zmluva-novak.pdf failed"
    end
  end

  class FailingMailer < ApplicationMailer
    def hello = raise(Net::SMTPFatalError.new("550 <jan.novak@example.com> rejected"))
  end

  test "an error in a request is reported without identifying the signed-in user" do
    users(:one).update_column(:confirmed_at, Time.current)
    sign_in users(:one)

    reports = capture_reports do
      with_routing do |routes|
        routes.draw { get "/failing", to: "request_error_reports_test/failing#show" }
        assert_raises(RuntimeError) { get "/failing" }
      end
    end

    report = reports.sole
    assert_equal RollbarReport::FILTERED_MESSAGE, report.dig("data", :body, :trace, :exception, :message)
    assert_nil report.dig("data", :person)
  end

  test "a failed request is reported with technical data only" do
    reports = capture_reports do
      with_routing do |routes|
        routes.draw { get "/bundles/:id/failing", to: "request_error_reports_test/failing_with_cause#show" }
        assert_raises(RuntimeError) do
          get "/bundles/2f1c0b7e-1111-2222-3333-444455556666/failing?recipient=abc",
            headers: { "User-Agent" => "Mozilla/5.0 Test", "Accept-Language" => "sk", "Forwarded" => "for=203.0.113.7" }
        end
      end
    end

    data = reports.sole["data"]
    leaked = %w[jan.novak@example.com zmluva-novak.pdf 2f1c0b7e-1111-2222-3333-444455556666 Mozilla/5.0 203.0.113.7 recipient].select { data.to_s.include?(it) }
    assert_empty leaked
    chain = data.dig(:body, :trace_chain)
    assert_equal [ "RuntimeError", "ActiveRecord::RecordNotUnique" ], chain.map { it.dig(:exception, :class) }
    assert_equal [ RollbarReport::FILTERED_MESSAGE ] * 2, chain.map { it.dig(:exception, :message) }
    assert_equal "request_error_reports_test/failing_with_cause#show", data[:context]
    assert_equal [ :method, :request_id ], data[:request].keys.sort
    assert_equal "GET", data.dig(:request, :method)
    assert_match(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/, data.dig(:request, :request_id))
    frames = chain.flat_map { it[:frames] }
    assert frames.any?
    assert frames.all? { (it.keys - %i[filename lineno colno method]).empty? && it.key?(:filename) && it.key?(:lineno) }
  end

  test "a failed mail delivery is reported without the address" do
    reports = capture_reports do
      assert_raises(Net::SMTPFatalError) { FailingMailer.hello.deliver_now }
    end

    data = reports.sole["data"]
    assert_not_includes data.to_s, "jan.novak"
    assert_nil data[:request]
    assert_equal({ job: "RequestErrorReportsTest::FailingMailer", action: "hello" }, data.dig(:body, :trace, :extra))
  end

  test "a request for a page that does not exist is not reported" do
    reports = capture_reports { without_detailed_exceptions { get "/config/secrets.yaml" } }

    assert_response :not_found
    assert_empty reports
  end

  private

  # Rollbar is disabled in tests; this turns it on and keeps the reports instead of sending them. Rollbar
  # sends its own internal errors directly, to an endpoint that is not listening here.
  def capture_reports(&)
    reports = []
    Rollbar.with_config(enabled: true, access_token: "test", endpoint: "http://127.0.0.1:9/", use_async: true, async_handler: ->(payload) { reports << payload }, &)
    reports
  end

  # Production shows no detailed error pages, and only then Rollbar reports routing errors.
  def without_detailed_exceptions
    env_config = Rails.application.env_config
    detailed = env_config["action_dispatch.show_detailed_exceptions"]
    env_config["action_dispatch.show_detailed_exceptions"] = false
    yield
  ensure
    env_config["action_dispatch.show_detailed_exceptions"] = detailed
  end
end
