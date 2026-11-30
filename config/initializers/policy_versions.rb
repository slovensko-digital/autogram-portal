# Versions of the terms and the privacy policy that users accept (UserPolicyConsent), from ENV
# TERMS_VERSION / PRIVACY_VERSION. Set them to the <meta name="version"> of the document on
# sluzby.slovensko.digital, e.g. 2026-12-01T00:00:00Z. A version that is a time takes effect at that
# time and until then consent with an earlier version is enough, so it can be set ahead of time.
module PolicyVersions
  def self.current
    { "terms" => ENV.fetch("TERMS_VERSION", "1"), "privacy" => ENV.fetch("PRIVACY_VERSION", "1") }
  end

  def self.in_force?(version, at: Time.current)
    Time.iso8601(version) <= at
  rescue ArgumentError
    true
  end
end
