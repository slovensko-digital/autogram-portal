require "test_helper"

class TermsChangeMailerTest < ActionMailer::TestCase
  # An SMTP server that turns mail away for a while, e.g. over its sending limit.
  class BusySmtp
    def initialize(_settings) = nil
    def deliver!(_mail) = raise(Net::SMTPServerBusy, "421 too many messages, try again later")
  end
  ActionMailer::Base.add_delivery_method :busy_smtp, BusySmtp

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

  test "the notice starts with its heading, without a badge" do
    html = TermsChangeMailer.with(user: @user, variant: "basic").notice.html_part.body.decoded

    assert_not_includes html, "Zmena podmienok"
    assert_not_includes html, "border-radius: 999px"
  end

  test "the notice is in the user's locale" do
    @user.update_columns(locale: "en")

    mail = TermsChangeMailer.with(user: @user, variant: "basic").notice

    assert_equal I18n.t("terms_change_mailer.notice.subject", locale: :en), mail.subject
    assert_not_equal I18n.t("terms_change_mailer.notice.subject", locale: :sk), mail.subject
  end

  test "a mail the SMTP server turns away for a while is sent again later" do
    queue_adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :test
    delivery_method = TermsChangeMailer.delivery_method
    TermsChangeMailer.delivery_method = :busy_smtp
    job = TermsChangeMailer.with(user: @user, variant: "basic").notice.deliver_later

    assert_enqueued_jobs 1 do
      job.perform_now
    end
  ensure
    TermsChangeMailer.delivery_method = delivery_method
    ActiveJob::Base.queue_adapter = queue_adapter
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
