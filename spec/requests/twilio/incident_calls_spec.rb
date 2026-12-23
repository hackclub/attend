require "rails_helper"

RSpec.describe "Twilio incident calls", type: :request do
  let(:report) { create(:incident_report, event: create(:event, name: "Example Camp"), priority: "s0") }

  before { allow_any_instance_of(Twilio::Security::RequestValidator).to receive(:validate).and_return(true) }

  around do |example|
    original = ENV["TWILIO_AUTH_TOKEN"]
    ENV["TWILIO_AUTH_TOKEN"] = "test-token"
    example.run
  ensure
    ENV["TWILIO_AUTH_TOKEN"] = original
  end

  it "tells responders about the one report" do
    report.update_columns(emergency_calls_placed_at: Time.current)

    post twilio_incident_voice_path(report)

    expect(response.body).to include("created at Example Camp. Press 1")
  end

  it "says when other reports share the call, and for which events" do
    other = create(:incident_report, event: create(:event, name: "Made-up Hackathon"), priority: "s0")
    IncidentReport.where(id: [ report.id, other.id ]).update_all(emergency_calls_placed_at: Time.current)

    post twilio_incident_voice_path(report)

    expect(response.body).to include("1 more emergency report came in at the same time, for Made-up Hackathon. Open Attend to read it.")
  end
end
