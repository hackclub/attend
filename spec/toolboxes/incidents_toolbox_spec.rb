require "rails_helper"

RSpec.describe IncidentsToolbox do
  let(:event) { create(:event) }
  let(:admin) { create(:user, global_role: "global_admin") }
  let(:incident) { create(:incident, event: event, reported_by: admin) }

  def run(action, params = {}, actor:)
    toolbox = described_class.new(params: params.transform_keys(&:to_s))
    allow(toolbox).to receive(:current_user).and_return(actor)
    allow(toolbox).to receive(:current_event).and_return(event) if toolbox.respond_to?(:current_event, true)
    catch(:halt) { toolbox.public_send(action) }
    toolbox
  end

  describe "S0 and S1 incidents" do
    include ActiveJob::TestHelper

    let(:event) { create(:event, starts_at: 1.day.ago, ends_at: 1.day.from_now) }
    let(:new_incident) do
      { event_id: event.id, category: "behavior", severity: "s1", summary: "Made-up summary", reporter_phone: "+14155550177" }
    end

    it "files a new one with HQ and says so" do
      toolbox = nil
      expect { toolbox = run(:create, new_incident, actor: admin) }
        .to change(IncidentReport, :count).by(1).and have_enqueued_job(SendIncidentReportToSlackJob)

      expect(Incident.last.hq_report).to have_attributes(priority: "s1", reporter_phone: "+14155550177", user: admin)
      expect(payload(toolbox)[:hq_notice]).to eq("Filed with Hack Club HQ.")
    end

    it "saves nothing when there's no number HQ can call back on" do
      expect {
        expect { run(:create, new_incident.except(:reporter_phone), actor: admin) }
          .to raise_error(ActiveRecord::RecordInvalid, /HQ report: Reporter phone/)
      }.to not_change(Incident, :count).and not_change(IncidentReport, :count)
    end

    it "files an existing one when it's raised to S0" do
      expect { run(:update, { incident_id: incident.id, severity: "s0", reporter_phone: "+14155550177" }, actor: admin) }
        .to change(IncidentReport, :count).by(1).and have_enqueued_job(InitiateEmergencyIncidentCallsJob)
      expect(incident.reload.severity).to eq("s0")
    end

    it "logs and updates lower levels without HQ" do
      expect {
        run(:create, new_incident.merge(severity: "s2").except(:reporter_phone), actor: admin)
        run(:update, { incident_id: incident.id, status: "in_review" }, actor: admin)
      }.not_to change(IncidentReport, :count)
      expect(incident.reload.status).to eq("in_review")
    end
  end

  def payload(toolbox) = JSON.parse(toolbox.instance_variable_get(:@_response)[:content].first[:text], symbolize_names: true)

  it "adds a comment and lists it back" do
    toolbox = run(:add_comment, { incident_id: incident.id, body: "Spoke to both attendees." }, actor: admin)
    expect(payload(toolbox)[:comments].map { |c| c[:body] }).to include("Spoke to both attendees.")
    expect(incident.comments.count).to eq(1)
  end
end
