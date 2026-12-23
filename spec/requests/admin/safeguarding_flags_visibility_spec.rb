require "rails_helper"

# Who is flagged as high support, and who holds a freedom waiver, are
# safeguarding facts: only event admins, safeguarding leads and members of the
# event's series see them, or can pick people out by them.
RSpec.describe "Safeguarding flags by role", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event) }
  let!(:flagged) do
    create(:participant_event, event: event,
      participant: create(:participant, legal_first_name: "Flagged", legal_last_name: "Example"))
  end
  let!(:other) do
    create(:participant_event, event: event,
      participant: create(:participant, legal_first_name: "Other", legal_last_name: "Example"))
  end

  before do
    flagged.create_safeguarding_info!(high_support_flag: true, freedom_waiver_granted: true, can_leave_unaccompanied: true)
  end

  def staff(role)
    create(:user).tap { |user| create(:event_role_assignment, user: user, event: event, role: role) }
  end

  def series_member
    event.update!(event_series: event.event_series || create(:event_series))
    create(:user).tap { |user| create(:series_role_assignment, user: user, event_series: event.event_series) }
  end

  describe "the event dashboard" do
    it "leaves the high support count and names out for ops, limited and read-only staff" do
      [ staff("ops"), staff("limited"), create(:user, global_role: "read_only") ].each do |user|
        sign_in user
        get admin_event_dashboard_path(event.slug)

        expect(response).to have_http_status(:ok)
        expect(response.body).not_to include("High support", "Flagged Example")
      end
    end

    it "keeps them for event admins, safeguarding leads and series members" do
      [ staff("event_admin"), staff("safeguarding_lead"), series_member ].each do |user|
        sign_in user
        get admin_event_dashboard_path(event.slug)

        expect(response.body).to include("High support participants", "Flagged Example")
      end
    end
  end

  describe "the participants list" do
    it "drops the badge and ignores the flag filter without safeguarding access" do
      %w[ops limited].each do |role|
        sign_in staff(role)
        get admin_event_participants_path(event.slug, flag: "high_support")

        expect(response.body).to include("Flagged Example", "Other Example")
        expect(response.body).not_to include("High support")
      end
    end

    it "keeps both for a safeguarding lead" do
      sign_in staff("safeguarding_lead")
      get admin_event_participants_path(event.slug, flag: "high_support")

      expect(response.body).to include("Flagged Example", "High support")
      expect(response.body).not_to include("Other Example")
    end
  end

  describe "the participants table" do
    # Names of the people on the page, whatever order they come in.
    def rows
      Nokogiri::HTML(response.body).css("td[data-column='first_name']").map { |cell| cell.text.strip }
    end

    it "drops the columns, filters and groupings without safeguarding access" do
      %w[ops limited].each do |role|
        sign_in staff(role)

        %w[high_support freedom_waiver_granted].each do |field|
          %w[and or].each do |logic|
            get table_admin_event_participants_path(event.slug, filter_logic: logic,
              filters: { "0" => { field: field, operator: "is", value: "true" } })
            expect(rows).to contain_exactly("Flagged", "Other")
            expect(response.body).not_to include("table-filter-tokens")
          end

          get table_admin_event_participants_path(event.slug, group_by: field)
          expect(response.body).not_to include("Granted", "High support", "Freedom waiver")
          expect(response.body).not_to include('data-column="high_support"', 'data-column="freedom"')
          expect(response.body).to include('data-group-id="awaiting-participant"')
        end
      end
    end

    it "keeps them for an event admin" do
      sign_in staff("event_admin")

      get table_admin_event_participants_path(event.slug,
        filters: { "0" => { field: "high_support", operator: "is", value: "true" } })
      expect(rows).to eq([ "Flagged" ])
      expect(response.body).to include('data-column="high_support"', 'data-column="freedom"')

      get table_admin_event_participants_path(event.slug, group_by: "freedom_waiver_granted")
      expect(response.body).to include('data-group-id="granted"', 'data-group-id="not-granted"')
    end
  end

  describe "the participants API" do
    def payload_for(user)
      get api_v1_event_participants_path(event_id: event.slug),
        headers: { "Authorization" => "Bearer #{MobileToken.generate_for(user).token}" }
      JSON.parse(response.body)["participants"].find { |p| p["participant_event_id"] == flagged.id }
    end

    it "omits the flags without safeguarding access" do
      %w[ops limited].each do |role|
        expect(payload_for(staff(role)).keys).to include("has_anaphylaxis_risk")
        expect(payload_for(staff(role)).keys).not_to include("high_support_flag", "can_leave_unaccompanied")
      end
    end

    it "sends them to event admins, safeguarding leads and series members" do
      [ staff("event_admin"), staff("safeguarding_lead"), series_member ].each do |user|
        expect(payload_for(user)).to include("high_support_flag" => true, "can_leave_unaccompanied" => true)
      end
    end
  end
end
