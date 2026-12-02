require "test_helper"

class TermsChangeMailerTest < ActionMailer::TestCase
  setup do
    @user = users(:one)
    @user.update_columns(locale: "sk")
  end

  test "the Basic variant describes the Basic limit and the consent at sign-in" do
    mail = TermsChangeMailer.with(user: @user, variant: "basic").notice

    assert_equal [ @user.email ], mail.to
    assert_equal "Zmena obchodných podmienok a cenníka Autogram Portalu od 1. 1. 2027", mail.subject
    each_part(mail) do |body|
      assert_changes_in body
      assert_includes body, "požiadame o súhlas"
      assert_includes body, TermsChangeMailer::TERMS_URL
      assert_includes body, TermsChangeMailer::PRICE_LIST_URL
      assert_not_includes body, "PRO"
    end
  end

  test "the PRO variant describes the price and the objection" do
    mail = TermsChangeMailer.with(user: @user, variant: "pro").notice

    each_part(mail) do |body|
      assert_changes_in body
      assert_includes body, "do 31. decembra 2026"
      assert_includes body, "podpora@slovensko.digital"
      assert_includes body, TermsChangeMailer::TERMS_URL
      assert_includes body, TermsChangeMailer::PRICE_LIST_URL
      assert_not_includes body, "Basic"
    end
  end

  test "the notice is in the user's locale" do
    @user.update_columns(locale: "en")

    mail = TermsChangeMailer.with(user: @user, variant: "basic").notice

    assert_equal I18n.t("terms_change_mailer.notice.subject", locale: :en), mail.subject
    assert_not_equal I18n.t("terms_change_mailer.notice.subject", locale: :sk), mail.subject
  end

  private

  # Only the two changes, without the details the terms describe.
  def assert_changes_in(body)
    assert_includes body, "Presnejšie sme opísali, kedy sa Dokument odoslaný na podpis započíta."
    assert_includes body, "Pribudli podmienky bezplatného Testovacieho prostredia na agp.dev.slovensko.digital."
    [ "Ďalšie výzvy", "10 Dokumentov", "najviac raz" ].each { |detail| assert_not_includes body, detail }
  end

  def each_part(mail)
    [ mail.html_part, mail.text_part ].each { |part| yield CGI.unescapeHTML(part.body.decoded) }
  end
end
