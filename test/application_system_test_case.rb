require "test_helper"

class ApplicationSystemTestCase < ActionDispatch::SystemTestCase
  # Capybara 3.40.0 cannot reset a Chrome 158 session (teamcapybara/capybara#2865), so the tests run in Chrome for
  # Testing 157, which Selenium Manager downloads. Remove the pin once a Capybara release fixes it.
  CHROME_VERSION = "157".freeze

  # Signing in the browser waits for the server, which takes over 2 seconds on a busy CI runner.
  Capybara.default_max_wait_time = 5

  # Selenium Manager finds Chrome for Testing CHROME_VERSION and its driver once, before the parallel workers start:
  # workers running it at the same time can get the driver of another Chrome version.
  def self.pinned_chrome_paths
    @pinned_chrome_paths ||= begin
      Selenium::WebDriver::Chrome::Service.driver_path = nil
      finder = Selenium::WebDriver::DriverFinder.new(Selenium::WebDriver::Chrome::Options.new(browser_version: CHROME_VERSION), Selenium::WebDriver::Chrome::Service.new)
      { browser: finder.browser_path, driver: finder.driver_path }
    end
  end
  pinned_chrome_paths

  # driven_by preloads the driver of the installed Chrome (ActionDispatch::SystemTesting::Browser#preload), which the
  # pinned one replaces.
  def self.pin_chrome(options)
    options.browser_version = CHROME_VERSION
    options.binary = pinned_chrome_paths[:browser]
    Selenium::WebDriver::Chrome::Service.driver_path = pinned_chrome_paths[:driver]
  end

  driven_by :selenium, using: :headless_chrome, screen_size: [ 1400, 1400 ] do |options|
    pin_chrome(options)
  end
end
