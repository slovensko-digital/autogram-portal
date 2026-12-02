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
# Emails the change of the terms and the price list taking effect on EFFECTIVE_ON (TermsChangeMailer) and records
# who got it, so everyone gets it at most once. Sent only by hand from the console:
#
#   TermsChangeNotice.recipients.count
#   TermsChangeNotice.deliver_all(dry_run: true)   # counts those not notified yet, sends nothing
#   TermsChangeNotice.deliver_all                  # sends
#   GoodJob::Job.discarded.where(job_class: "TermsChangeMailer::DeliveryJob").count   # mails that failed for good
#
# A mail the SMTP server turns away for a while is retried over a few hours (TermsChangeMailer::DeliveryJob).
class TermsChangeNotice < ApplicationRecord
  EFFECTIVE_ON = Date.new(2027, 1, 1)

  belongs_to :user

  validates :effective_on, presence: true
  validates :variant, inclusion: { in: TermsChangeMailer::VARIANTS }

  # Owners of PRO organizations, also without consent: PRO is ordered, so their address is known to be theirs.
  def self.pro_owners
    User.where(id: Membership.owner.joins(:tenant).merge(Tenant.pro).select(:user_id))
  end

  # Users who signed up (confirmed email, accepted the terms) and have a personal (Basic) organization, except
  # PRO owners, who get the PRO variant. Members invited to an organization who never accepted the terms, for
  # example those who work only in a PRO organization, are left out.
  def self.basic_users
    User.where.not(confirmed_at: nil)
      .where(id: UserPolicyConsent.where(policy_type: "terms").select(:user_id))
      .where(id: Membership.joins(:tenant).merge(Tenant.basic).select(:user_id))
      .where.not(id: pro_owners.select(:id))
  end

  def self.recipients
    basic_users.or(pro_owners)
  end

  # Emails every recipient not notified yet and returns how many got each variant; a dry run only counts them.
  # Each notice is recorded in the transaction that enqueues its mail, so a rerun after an interruption goes on
  # with those left.
  def self.deliver_all(dry_run: false)
    { "basic" => basic_users, "pro" => pro_owners }.to_h do |variant, users|
      pending = users.where.not(id: where(effective_on: EFFECTIVE_ON).select(:user_id))
      next [ variant, pending.count ] if dry_run

      sent = 0
      pending.find_each do |user|
        deliver(user, variant)
        sent += 1
      end
      [ variant, sent ]
    end
  end

  def self.deliver(user, variant)
    transaction do
      create!(user: user, effective_on: EFFECTIVE_ON, variant: variant)
      TermsChangeMailer.with(user: user, variant: variant).notice.deliver_later
    end
  end
  private_class_method :deliver
end
