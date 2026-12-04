require "test_helper"

class PolicyVersionsTest < ActiveSupport::TestCase
  test "a version that is not a time is in force right away" do
    assert PolicyVersions.in_force?("1")
  end

  test "a version that is a time takes effect at that time" do
    assert_not PolicyVersions.in_force?("2026-12-01T00:00:00Z", at: Time.utc(2026, 11, 30, 23, 59, 59))
    assert PolicyVersions.in_force?("2026-12-01T00:00:00Z", at: Time.utc(2026, 12, 1))
  end

  test "versions come from ENV" do
    original = ENV["PRIVACY_VERSION"]
    ENV["PRIVACY_VERSION"] = "2026-12-01T00:00:00Z"

    assert_equal({ "terms" => "1", "privacy" => "2026-12-01T00:00:00Z" }, PolicyVersions.current)
  ensure
    ENV["PRIVACY_VERSION"] = original
  end
end
