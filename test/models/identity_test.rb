# == Schema Information
#
# Table name: identities
#
#  id         :bigint           not null, primary key
#  provider   :string           not null
#  uid        :string           not null
#  created_at :datetime         not null
#  updated_at :datetime         not null
#  user_id    :bigint           not null
#
# Indexes
#
#  index_identities_on_provider_and_uid      (provider,uid) UNIQUE
#  index_identities_on_user_id               (user_id)
#  index_identities_on_user_id_and_provider  (user_id,provider) UNIQUE
#
# Foreign Keys
#
#  fk_rails_...  (user_id => users.id)
#
require "test_helper"

class IdentityTest < ActiveSupport::TestCase
  test "names providers for people" do
    assert_equal "Microsoft", Identity.provider_name("entra_id")
    assert_equal "Google", Identity.provider_name(:google_oauth2)
  end
end
