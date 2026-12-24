require "rails_helper"

RSpec.describe IncidentComment, type: :model do
  let(:incident) { create(:incident) }

  it "needs a body" do
    comment = build(:incident_comment, incident: incident, body: " ")

    expect(comment).not_to be_valid
    expect(comment.errors[:body]).to include("can't be blank")
  end

  it "moves the incident to the status it carries" do
    expect { create(:incident_comment, incident: incident, new_status: "in_review") }
      .to change { incident.reload.status }.from("open").to("in_review")
  end

  it "leaves the incident's status alone when it carries none" do
    expect { create(:incident_comment, incident: incident) }
      .not_to change { incident.reload.status }
  end

  it "stores the body encrypted" do
    comment = create(:incident_comment, incident: incident, body: "Made-up private detail")

    expect(comment.reload.body).to eq("Made-up private detail")
    expect(comment.ciphertext_for(:body)).not_to include("Made-up private detail")
  end
end
