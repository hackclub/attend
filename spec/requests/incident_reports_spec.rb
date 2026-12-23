require "rails_helper"

RSpec.describe "Public incident form", type: :request do
  include Devise::Test::IntegrationHelpers

  let!(:event) { create(:event, name: "Example Camp", starts_at: 1.day.ago, ends_at: 1.day.from_now) }

  it "points organizers at their event's incident log" do
    organizer = create(:user, email: "organizer-public@example.com")
    EventRoleAssignment.create!(user: organizer, event: event, role: "ops")
    sign_in organizer

    get incident_report_path
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Organizing one of these events?", new_admin_event_incident_path(event))
  end

  it "says nothing about the log to a participant" do
    sign_in create(:user, email: "attendee-public@example.com")
    get incident_report_path
    expect(response.body).not_to include("Organizing one of these events?")
  end

  describe "past events that aren't on Attend" do
    let(:report_params) do
      { reporter_name: "Sam Fictional", reporter_email: "sam-fictional@example.com", reporter_phone: "+14155550150",
        reporter_role: "participant", incident_type: "event_safety", priority: "s2", summary: "Made-up summary", details: "Made-up details" }
    end

    before do
      Setting.incident_reports_custom_events = "Example Camp 2019"
      sign_in create(:user, email: "custom-event-public@example.com")
    end

    it "takes a name from the list" do
      expect {
        post incident_report_path, params: { incident_report: report_params, event_choice: "custom:Example Camp 2019" }
      }.to change(IncidentReport, :count).by(1)
      expect(IncidentReport.last.custom_event_name).to eq("Example Camp 2019")
    end

    it "asks for an event when the name isn't on the list" do
      expect {
        post incident_report_path, params: { incident_report: report_params, event_choice: "custom:Something typed in" }
      }.not_to change(IncidentReport, :count)
      expect(response.body).to include("Please choose an event")
    end
  end

  describe "support gate" do
    it "asks what they need before showing the form" do
      get incident_report_path
      html = Nokogiri::HTML(response.body)

      gate = html.at_css('[data-incident-report-target="gate"]')
      section = html.at_css('[data-incident-report-target="reportSection"]')
      expect(gate["class"]).not_to include("hidden")
      expect(gate.text).to include("Report a safety concern", "Get help with my event")
      expect(section["class"]).to include("hidden")
      expect(section.at_css("form")).to be_present
      expect(html.at_css('[data-incident-report-target="supportPanel"] a[href^="mailto:"]')).to be_present
    end

    it "skips the question when re-rendering a failed submit" do
      sign_in create(:user, email: "rerender-public@example.com")
      post incident_report_path, params: { incident_report: { summary: "" }, event_choice: event.id }
      expect(response).to have_http_status(:unprocessable_content)
      html = Nokogiri::HTML(response.body)

      expect(html.at_css('[data-incident-report-target="gate"]')["class"]).to include("hidden")
      expect(html.at_css('[data-incident-report-target="reportSection"]')["class"]).not_to include("hidden")
    end
  end

  it "labels the catch-all type as a safety concern" do
    get incident_report_path
    expect(response.body).to include("Other safety or wellbeing concern")
    expect(response.body).not_to include(">Other</option>")
  end

  it "warns about misuse next to the submit button without scaring off genuine reports" do
    get incident_report_path
    submit = Nokogiri::HTML(response.body).at_css('input[type="submit"][value="Submit report"]')
    form = submit.ancestors("form").first
    expect(form.text.squish).to include("permanent ban from all Hack Club events", "report it anyway")
  end

  it "keeps the draft for a login only, whichever Log in button starts it" do
    get incident_report_path
    html = Nokogiri::HTML(response.body)

    login = html.at_css("form#incident-login")
    expect(login["action"]).to eq(user_hack_club_omniauth_authorize_path)
    expect(login["data-action"]).to include("submit->incident-report#saveForLogin")
    expect(html.at_css('[data-incident-report-target="loginPrompt"] button')["form"]).to eq("incident-login")
  end

  it "renders for signed-out visitors with the levels and a link to the triage chart" do
    get incident_report_path
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("S0 · High priority", "/docs/organizers/reporting-incidents")
  end
end
