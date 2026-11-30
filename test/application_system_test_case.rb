require "test_helper"

class ApplicationSystemTestCase < ActionDispatch::SystemTestCase
  # Capybara 3.40.0 cannot reset a Chrome 158 session (teamcapybara/capybara#2865), so the tests run in Chrome for
  # Testing 157, which Selenium Manager downloads. Remove the pin once a Capybara release fixes it.
  CHROME_VERSION = "157".freeze

  # driven_by preloads the driver and the browser of the installed Chrome (ActionDispatch::SystemTesting::Browser#preload);
  # without them, Selenium Manager finds those of CHROME_VERSION.
  def self.pin_chrome(options)
    options.browser_version = CHROME_VERSION
    options.binary = nil
    Selenium::WebDriver::Chrome::Service.driver_path = nil
  end

  driven_by :selenium, using: :headless_chrome, screen_size: [ 1400, 1400 ] do |options|
    pin_chrome(options)
  end
end
