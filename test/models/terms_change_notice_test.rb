require "test_helper"

# == Schema Information
#
# Table name: terms_change_notices
#
#  id           :bigint           not null, primary key
#  effective_on :date             not null
#  variant      :string           not null
#  created_at   :datetime         not null
#  user_id      :bigint           not null
#
# Indexes
#
#  index_terms_change_notices_on_user_id_and_effective_on  (user_id,effective_on) UNIQUE
#
# Foreign Keys
#
#  fk_rails_...  (user_id => users.id) ON DELETE => cascade
#
class TermsChangeNoticeTest < ActiveSupport::TestCase
  include ActionMailer::TestHelper

  setup do
    ActionMailer::Base.deliveries.clear
    @pro = Tenant.create!(name: "Firma PRO", plan: :pro)
  end

  test "a confirmed user who accepted the terms and has a personal organization gets the Basic notice" do
    user = signed_up_user("jana@example.com")

    assert_includes TermsChangeNotice.basic_users, user
    assert_includes TermsChangeNotice.recipients, user

    TermsChangeNotice.deliver_all

    assert_equal [ "basic" ], notices_of(user).pluck(:variant)
    assert_equal [ TermsChangeNotice::EFFECTIVE_ON ], notices_of(user).pluck(:effective_on)
    assert_equal [ TermsChangeMailer.with(user: user, variant: "basic").notice.subject ], subjects_to(user)
  end

  test "a member invited to an organization who never accepted the terms gets nothing" do
    user = User.find_or_invite!("invited@example.com")
    @pro.memberships.create!(user: user)

    assert_not_includes TermsChangeNotice.recipients, user
  end

  test "an unconfirmed sign-up gets nothing" do
    user = signed_up_user("unconfirmed@example.com", confirmed: false)

    assert_not_includes TermsChangeNotice.recipients, user
  end

  test "a member of a PRO organization without consent gets nothing" do
    user = signed_up_user("member@example.com", consent: false)
    @pro.memberships.create!(user: user)

    assert_not_includes TermsChangeNotice.recipients, user
  end

  test "a member of a PRO organization with consent gets the Basic notice for the personal organization" do
    user = signed_up_user("member@example.com")
    @pro.memberships.create!(user: user)

    assert_includes TermsChangeNotice.basic_users, user
  end

  test "an owner of a PRO organization gets only the PRO notice, also unconfirmed and with a personal organization" do
    confirmed = signed_up_user("owner@example.com")
    unconfirmed = User.find_or_invite!("new-owner@example.com")
    @pro.memberships.create!(user: confirmed, role: :owner)
    Tenant.create!(name: "Iná PRO", plan: :pro).memberships.create!(user: unconfirmed, role: :owner)

    assert_not_includes TermsChangeNotice.basic_users, confirmed
    assert_includes TermsChangeNotice.pro_owners, unconfirmed

    TermsChangeNotice.deliver_all

    assert_equal [ "pro" ], notices_of(confirmed).pluck(:variant)
    assert_equal [ "pro" ], notices_of(unconfirmed).pluck(:variant)
    assert_equal 1, delivered_to(confirmed).size
    assert_includes delivered_to(confirmed).sole.text_part.body.decoded, "31. decembra 2026"
  end

  test "an owner of two PRO organizations gets one notice" do
    user = signed_up_user("owner@example.com")
    @pro.memberships.create!(user: user, role: :owner)
    Tenant.create!(name: "Druhá PRO", plan: :pro).memberships.create!(user: user, role: :owner)

    assert_equal 1, TermsChangeNotice.recipients.where(id: user).count

    TermsChangeNotice.deliver_all

    assert_equal 1, delivered_to(user).size
  end

  test "a dry run counts the notices and sends nothing" do
    signed_up_user("jana@example.com")
    @pro.memberships.create!(user: signed_up_user("owner@example.com"), role: :owner)
    expected = { "basic" => TermsChangeNotice.basic_users.count, "pro" => TermsChangeNotice.pro_owners.count }
    assert_operator expected["pro"], :>=, 1

    assert_no_emails do
      assert_no_difference "TermsChangeNotice.count" do
        assert_equal expected, TermsChangeNotice.deliver_all(dry_run: true)
      end
    end
  end

  test "a second run sends nothing to those already notified" do
    user = signed_up_user("jana@example.com")
    first = TermsChangeNotice.deliver_all
    assert_operator first["basic"], :>=, 1
    late = signed_up_user("late@example.com")
    ActionMailer::Base.deliveries.clear

    assert_equal({ "basic" => 1, "pro" => 0 }, TermsChangeNotice.deliver_all)

    assert_empty delivered_to(user)
    assert_equal 1, delivered_to(late).size
    assert_equal({ "basic" => 0, "pro" => 0 }, TermsChangeNotice.deliver_all(dry_run: true))
  end

  test "a deleted user takes their notices along" do
    user = signed_up_user("jana@example.com")
    TermsChangeNotice.deliver_all

    assert_difference "TermsChangeNotice.count", -1 do
      user.destroy!
    end
  end

  private

  def signed_up_user(email, confirmed: true, consent: true)
    user = User.create!(email: email, confirmed_at: (Time.current if confirmed))
    user.policy_consents.create!(policy_type: "terms", policy_version: "1", source: "email_signup", accepted_at: Time.current) if consent
    user
  end

  def notices_of(user)
    TermsChangeNotice.where(user: user)
  end

  def delivered_to(user)
    ActionMailer::Base.deliveries.select { |mail| mail.to == [ user.email ] }
  end

  def subjects_to(user)
    delivered_to(user).map(&:subject)
  end
end
