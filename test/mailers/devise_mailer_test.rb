require "test_helper"

class DeviseMailerTest < ActionMailer::TestCase
  setup do
    @user = users(:one)
  end

  test "magic link email says the link works once and when it expires" do
    {
      "sk" => "Odkaz je platný 20 minút a môžete ho použiť iba raz.",
      "en" => "The link is valid for 20 minutes and can be used only once."
    }.each do |locale, notice|
      @user.update_columns(locale: locale)

      mail = DeviseMailer.magic_link(@user, "token", false)

      assert_includes mail.text_part.body.to_s, notice
      assert_includes mail.html_part.body.to_s, notice
    end
  end

  test "magic link carries no remember me" do
    mail = DeviseMailer.magic_link(@user, "token", true)

    refute_includes mail.text_part.body.to_s, "remember_me"
    refute_includes mail.html_part.body.to_s, "remember_me"
  end
end
