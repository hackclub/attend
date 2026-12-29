# What an invitation says about the person it was sent to, sent along on the
# Hack Club Auth authorize URL so a new account's signup form starts filled in
# (see "Prefilling user information" in HCA's OAuth guide). People who already
# have an HCA account never see it, and every prefilled field stays editable.
#
# It rides along as query parameters on the authorize URL, before anyone has
# signed in, so whoever opens a forwarded invitation link can read it. That is
# why only the address and name typed into the invitation go, and nothing else
# Attend has on file for the address, such as a birthday or phone number.
# Onboarding shows those once the account's email matches the invitation. Only
# open, unaccepted invitations prefill anything.
class HackClubAuthPrefill
  def self.from_session(session)
    token = session&.[]("invitation_token")
    return {} if token.blank?

    invitation = Invitation.find_by(token: token)
    return {} if invitation.nil? || invitation.expired? || invitation.accepted?

    new(invitation).params
  end

  def initialize(invitation)
    @invitation = invitation
  end

  def params
    first_name, last_name = @invitation.name.to_s.split(" ", 2)

    { login_hint: @invitation.email, email: @invitation.email, first_name: first_name, last_name: last_name }.compact
  end
end
