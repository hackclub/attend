require "rails_helper"

RSpec.describe HackClubAuthPrefill do
  let(:invitation) { create(:invitation, email: "invitee@example.com", sent_at: Time.current) }

  def prefill_for(token)
    described_class.from_session({ "invitation_token" => token })
  end

  it "sends the email and name on the invitation" do
    invitation.update!(name: "Dana Lee Example")

    expect(prefill_for(invitation.token)).to eq(
      login_hint: "invitee@example.com", email: "invitee@example.com", first_name: "Dana", last_name: "Lee Example"
    )
  end

  # The link can be forwarded, and nobody has signed in yet.
  it "sends nothing Attend has on file for the invitee" do
    create(:participant, email: "invitee@example.com", legal_first_name: "Dana", legal_last_name: "Lee",
      date_of_birth: Date.new(2009, 4, 2), phone: "+12025550143", country_of_residence: "United Kingdom")

    expect(prefill_for(invitation.token)).to eq(login_hint: "invitee@example.com", email: "invitee@example.com")
  end

  it "sends nothing without an open invitation" do
    expect(described_class.from_session({})).to eq({})
    expect(described_class.from_session(nil)).to eq({})
    expect(prefill_for("nope")).to eq({})
    expect(prefill_for(create(:invitation, :accepted).token)).to eq({})
    expect(prefill_for(create(:invitation, :expired).token)).to eq({})
  end
end
