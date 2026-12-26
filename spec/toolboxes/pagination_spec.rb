require "rails_helper"

# Toolchest advertises a param's default but doesn't apply it, so a list tool
# has to cope with a call that leaves limit out.
RSpec.describe "MCP pagination", type: :toolbox do
  let(:event) { create(:event) }
  let(:admin) { create(:user, global_role: "global_admin") }
  let(:auth) do
    application = Toolchest::OauthApplication.create!(name: "Fictional Client", redirect_uri: "https://client.example.com/callback")
    token = Toolchest::OauthAccessToken.create_for(application: application, resource_owner_id: admin.id, scopes: "participants:read")
    Toolchest::AuthContext.new(resource_owner: admin, scopes: token.scopes_array, token: token)
  end
  let!(:registrations) { create_list(:participant_event, 3, event: event) }

  def list(**params)
    call_tool("participant_events_index", params: { "event_id" => event.id, **params.stringify_keys }, as: auth)
    JSON.parse(tool_response.text)
  end

  it "uses the declared page size when limit is left out or null" do
    [ {}, { limit: nil } ].each do |params|
      page = list(**params)
      expect(page["registrations"].size).to eq(3)
      expect(page["next_offset"]).to be_nil
    end
  end

  it "reaches every row once by following next_offset, even when timestamps tie" do
    ParticipantEvent.where(id: registrations).update_all(created_at: Time.current)
    seen = []
    offset = 0
    while offset
      page = list(limit: 1, offset: offset)
      expect(page["total"]).to eq(3)
      seen.concat(page["registrations"].map { |row| row["participant_event_id"] })
      offset = page["next_offset"]
    end
    expect(seen).to match_array(registrations.map(&:id))
    expect(seen.size).to eq(3)
  end

  it "returns an empty page past the end" do
    page = list(offset: 10)
    expect(page["registrations"]).to eq([])
    expect(page["next_offset"]).to be_nil
  end
end
