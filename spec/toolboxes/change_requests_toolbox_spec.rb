require "rails_helper"

RSpec.describe ChangeRequestsToolbox, type: :toolbox do
  let(:event) { create(:event) }
  let(:user) { create(:user) }
  let(:auth) do
    application = Toolchest::OauthApplication.create!(name: "Fictional Client", redirect_uri: "https://client.example.com/callback")
    token = Toolchest::OauthAccessToken.create_for(application: application, resource_owner_id: user.id, scopes: "participants:read")
    Toolchest::AuthContext.new(resource_owner: user, scopes: token.scopes_array, token: token)
  end

  before do
    Current.reset
    create(:event_role_assignment, event: event, user: user, role: "event_admin")
  end
  after { Current.reset }

  it "pages through every request once, pending first" do
    registration = create(:participant_event, event: event)
    requests = %w[dismissed pending dismissed].map do |status|
      RegistrationChangeRequest.new(participant_event: registration, requested_by: create(:user), kind: :guardian, status: status,
        staff_audience: :event_admin, requested_changes: {
          "legal_first_name" => "Robin", "legal_last_name" => "Example", "email" => "robin@example.com", "relationship" => "parent"
        }).tap { |request| request.save!(validate: false) }
    end

    ids = []
    offset = 0
    while offset
      call_tool("change_requests_index", params: { "event_id" => event.id, "limit" => 2, "offset" => offset }, as: auth)
      page = JSON.parse(tool_response.text)
      expect(page["total"]).to eq(3)
      ids += page["change_requests"].map { |request| request["change_request_id"] }
      offset = page["next_offset"]
    end
    expect(ids.first).to eq(requests.second.id)
    expect(ids).to match_array(requests.map(&:id))
  end

  it "refuses a status it doesn't know instead of listing nothing" do
    call_tool("change_requests_index", params: { "event_id" => event.id, "status" => "aproved" }, as: auth)
    expect(tool_response).to be_error
    expect(tool_response).to include_text("status must be one of")
  end
end
