# Preview all emails at http://localhost:3000/rails/mailers/terms_change_mailer
class TermsChangeMailerPreview < ActionMailer::Preview
  def basic
    notice_for("basic")
  end

  def pro
    notice_for("pro")
  end

  private

  def notice_for(variant)
    user = User.new(email: "jana.novakova@example.com", locale: params[:locale] || "sk")
    TermsChangeMailer.with(user: user, variant: variant).notice
  end
end
