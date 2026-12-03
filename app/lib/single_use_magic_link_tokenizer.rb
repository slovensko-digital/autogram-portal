# Magic link tokens that sign in only once (devise-passwordless tokenizer, see its README "Single-use tokenizer").
# The token is valid while users.magic_link_used_at keeps the value it had when the token was generated; decoding
# uses it up by changing that value, so the same link and every link sent earlier stop working. Only the Devise
# strategy decodes tokens; the confirmation page reads them with User.find_by_token_for, which uses nothing up.
class SingleUseMagicLinkTokenizer
  def self.encode(resource, *, **)
    resource.generate_token_for(:magic_link)
  end

  def self.decode(token, resource_class, *, **)
    resource = resource_class.find_by_token_for(:magic_link, token.to_s)
    raise Devise::Passwordless::ExpiredTokenError unless resource

    # Compare-and-set, so two parallel confirmations of the same link cannot both sign in.
    used = resource_class.where(id: resource.id, magic_link_used_at: resource.magic_link_used_at)
      .update_all(magic_link_used_at: Time.current)
    raise Devise::Passwordless::ExpiredTokenError if used.zero?

    [ resource, {} ]
  end
end
