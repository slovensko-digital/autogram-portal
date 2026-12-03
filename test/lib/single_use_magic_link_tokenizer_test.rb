require "test_helper"

class SingleUseMagicLinkTokenizerTest < ActiveSupport::TestCase
  setup do
    @user = users(:one)
  end

  test "decode returns the user once" do
    token = SingleUseMagicLinkTokenizer.encode(@user)

    assert_equal [ @user, {} ], SingleUseMagicLinkTokenizer.decode(token, User)
    assert_raises(Devise::Passwordless::ExpiredTokenError) { SingleUseMagicLinkTokenizer.decode(token, User) }
    assert_not_nil @user.reload.magic_link_used_at
  end

  test "using one link invalidates earlier links" do
    first = SingleUseMagicLinkTokenizer.encode(@user)
    second = SingleUseMagicLinkTokenizer.encode(@user)

    SingleUseMagicLinkTokenizer.decode(first, User)

    assert_raises(Devise::Passwordless::ExpiredTokenError) { SingleUseMagicLinkTokenizer.decode(second, User) }
  end

  test "a new link works after a used one" do
    SingleUseMagicLinkTokenizer.decode(SingleUseMagicLinkTokenizer.encode(@user), User)

    token = SingleUseMagicLinkTokenizer.encode(@user.reload)

    assert_equal [ @user, {} ], SingleUseMagicLinkTokenizer.decode(token, User)
  end

  test "expired link is rejected" do
    token = SingleUseMagicLinkTokenizer.encode(@user)

    travel 21.minutes do
      assert_raises(Devise::Passwordless::ExpiredTokenError) { SingleUseMagicLinkTokenizer.decode(token, User) }
    end
    assert_nil @user.reload.magic_link_used_at
  end

  test "tampered link is rejected" do
    token = SingleUseMagicLinkTokenizer.encode(@user)

    assert_raises(Devise::Passwordless::ExpiredTokenError) { SingleUseMagicLinkTokenizer.decode("#{token}x", User) }
    assert_nil @user.reload.magic_link_used_at
  end

  test "encode_passwordless_token uses the tokenizer" do
    assert_equal @user, User.find_by_token_for(:magic_link, @user.encode_passwordless_token)
  end
end
