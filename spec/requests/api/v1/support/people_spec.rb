require "rails_helper"

RSpec.describe "Api::V1::Support::People", type: :request do
  let(:admin) { create(:user, global_role: :global_admin) }
  let(:token) { GlobalApiToken.generate_for(admin, name: "support desk", scopes: [ "support:people" ]) }
  let(:headers) { { "Authorization" => "Bearer #{token.token}" } }

  def json
    JSON.parse(response.body)
  end

  def search(headers: self.headers, **identifiers)
    post "/api/v1/support/people/search", params: identifiers, headers: headers, as: :json
  end

  around do |example|
    original = ENV["APP_HOST"]
    ENV["APP_HOST"] = "attend.example.test"
    example.run
  ensure
    ENV["APP_HOST"] = original
  end

  describe "POST /api/v1/support/people/search" do
    let(:event) { create(:event, name: "Pancake Hack", starts_at: 1.month.from_now, ends_at: 1.month.from_now + 2.days) }
    let(:participant) { create(:participant, legal_first_name: "Maya", legal_last_name: "Example", email: "maya@example.com") }
    let!(:registration) { create(:participant_event, participant: participant, event: event) }

    it "finds a participant by email, in any case, with how their registration is going" do
      search(emails: [ " Maya@Example.com " ])

      expect(response).to have_http_status(:ok)
      person = json["people"].sole
      expect(person).to include("type" => "participant", "name" => "Maya Example", "age" => 16, "matched_by" => [ "maya@example.com" ])

      entry = person["registrations"].sole
      expect(entry).to include(
        "id" => registration.id,
        "status_label" => "Awaiting Participant",
        "waiting_on" => "participant",
        "url" => "https://attend.example.test/admin/events/#{event.slug}/participants/#{registration.id}"
      )
      expect(entry["event"]).to include("name" => "Pancake Hack", "url" => "https://attend.example.test/admin/#{event.slug}")
      expect(entry["requirements"]).to include("key" => "guardian_portal", "owner" => "guardian", "met" => false)
    end

    it "finds a guardian, with the registrations of their children" do
      guardian = create(:guardian, email: "parent@example.com", email_undeliverable_at: Time.current)
      create(:guardian_participant_event, guardian: guardian, participant_event: registration, relationship: "Parent")

      search(emails: [ "parent@example.com" ])

      person = json["people"].sole
      expect(person).to include("type" => "guardian", "name" => "Jane Guardian", "email_undeliverable" => true)
      entry = person["registrations"].sole
      expect(entry["participant"]).to include("name" => "Maya Example", "email" => "maya@example.com")
      expect(entry["guardians"].sole).to include("relationship" => "Parent", "status" => "pending")
    end

    it "finds someone by a registration" do
      search(registration_ids: [ registration.id, "not-an-id" ])

      expect(json["people"].sole).to include("name" => "Maya Example", "matched_by" => [ registration.id ])
    end

    it "finds someone by the address they sign in with" do
      participant.update!(user: create(:user, email: "maya.signin@example.com"))

      search(emails: [ "maya.signin@example.com" ])

      expect(json["people"].sole).to include("id" => participant.id, "matched_by" => [ "maya.signin@example.com" ])
    end

    it "lists someone once, with everything that led to them" do
      participant.update!(user: create(:user, email: "maya@example.com", oidc_claims: { "slack_id" => "U0TESTMAYA" }))

      search(emails: [ "maya@example.com" ], slack_ids: [ "u0testmaya" ], registration_ids: [ registration.id ])

      expect(json["people"].sole["matched_by"]).to contain_exactly("maya@example.com", "U0TESTMAYA", registration.id)
    end

    # Anyone can type any ID into their profile. A match on it would put a
    # stranger's details next to a question that isn't theirs.
    it "ignores Slack IDs that Hack Club Auth didn't verify" do
      participant.update!(slack_user_id: "U0TESTMAYA", user: create(:user, slack_user_id: "U0TESTMAYA"))

      search(slack_ids: [ "U0TESTMAYA" ])

      expect(json["people"]).to be_empty
    end

    it "finds the people who run events" do
      organizer = create(:user, name: "Robin Example", oidc_claims: { "slack_id" => "U0TESTORG1" })
      create(:event_role_assignment, user: organizer, event: event, role: "event_admin")

      search(slack_ids: [ "U0TESTORG1" ])

      person = json["people"].sole
      expect(person).to include("type" => "organizer", "name" => "Robin Example")
      expect(person["events"].sole).to include("name" => "Pancake Hack")
    end

    it "puts coming events before past ones" do
      past = create(:event, starts_at: 2.months.ago, ends_at: 2.months.ago + 2.days)
      long_past = create(:event, starts_at: 1.year.ago, ends_at: 1.year.ago + 2.days)
      later = create(:event, starts_at: 3.months.from_now, ends_at: 3.months.from_now + 2.days)
      [ long_past, later, past ].each { |other| create(:participant_event, participant: participant, event: other) }

      search(emails: [ "maya@example.com" ])

      expect(json["people"].sole["registrations"].map { |entry| entry["event"]["slug"] }).to eq([ event, later, past, long_past ].map(&:slug))
    end

    it "says that health and safeguarding answers exist, not what they are" do
      Medical.create!(participant_event: registration, allergies: "SECRET-ALLERGY", medical_conditions: "SECRET-CONDITION")
      SafeguardingInfo.create!(participant_event: registration, high_support_notes: "SECRET-NOTE")

      search(emails: [ "maya@example.com" ])

      on_file = json["people"].sole["registrations"].sole["on_file"]
      expect(on_file["medical"]).to include("present" => true, "url" => end_with("/participants/#{registration.id}/medical"))
      expect(on_file["safeguarding"]).to include("present" => true)
      expect(response.body).not_to include("SECRET")
    end

    it "shows travel, but not the address a car sets off from" do
      create_travel = ->(attributes) { registration.travels.new(attributes).save!(validate: false) }
      create_travel.call(direction: "inbound", mode: "car", origin_address: "1 Secret Street", expected_arrival_time: event.starts_at)
      create_travel.call(direction: "outbound", mode: "train", train_departure_station: "Springfield", train_arrival_station: "Shelbyville", departure_time: event.ends_at)

      search(emails: [ "maya@example.com" ])

      travel = json["people"].sole["registrations"].sole["travel"]
      expect(travel["inbound"]).to include("mode" => "car", "route" => nil, "arrives_at" => be_present)
      expect(travel["outbound"]).to include("route" => "Springfield → Shelbyville")
      expect(response.body).not_to include("Secret Street")
    end

    it "records who was looked at, and for which ticket" do
      expect { search(emails: [ "maya@example.com" ], reference: "20012") }.to have_enqueued_job(AuditViewJob).with(
        hash_including(record_type: "Participant", record_id: participant.id, actor_user_id: admin.id,
          metadata: hash_including("reference" => "20012", "global_api_token_id" => token.id))
      )
    end

    it "records everyone else on the card as well" do
      guardian = create(:guardian, email: "parent@example.com")
      other_guardian = create(:guardian, email: "other@example.com")
      [ guardian, other_guardian ].each { |person| create(:guardian_participant_event, guardian: person, participant_event: registration) }

      search(emails: [ "parent@example.com" ])

      logged = enqueued_jobs.select { |job| job["job_class"] == "AuditViewJob" }.map { |job| job["arguments"].sole }
      expect(logged.map { |entry| [ entry["record_type"], entry["record_id"], entry["metadata"]["shown_with_another"] ] }).to contain_exactly(
        [ "Guardian", guardian.id, nil ],
        [ "Participant", participant.id, true ],
        [ "Guardian", other_guardian.id, true ]
      )
    end

    it "answers with nobody when nothing matches, or nothing was sent" do
      search(emails: [ "nobody@example.com" ])
      expect(json).to eq("people" => [])

      search
      expect(json).to eq("people" => [])
    end

    it "ignores anything that isn't a list of strings" do
      search(emails: { "0" => "maya@example.com" }, slack_ids: "U1", registration_ids: [ { "id" => registration.id } ])

      expect(json).to eq("people" => [])
    end
  end

  describe "who may use it" do
    it "takes an unrestricted global token" do
      search(headers: { "Authorization" => "Bearer #{GlobalApiToken.generate_for(admin).token}" })
      expect(response).to have_http_status(:ok)
    end

    it "refuses a token with another scope" do
      search(headers: { "Authorization" => "Bearer #{GlobalApiToken.generate_for(admin, scopes: [ "support:read" ]).token}" })
      expect(response).to have_http_status(:forbidden)
    end

    it "refuses the scope everything else" do
      get "/api/v1/events", headers: headers
      expect(response).to have_http_status(:forbidden)
    end

    it "refuses people who aren't global admins" do
      user = create(:user)
      search(headers: { "Authorization" => "Bearer #{MobileToken.generate_for(user).token}" })
      expect(response).to have_http_status(:forbidden)
    end

    it "refuses event keys and requests without a token" do
      event = create(:event)
      search(headers: { "Authorization" => "Bearer #{EventApiToken.generate_for(event, user: admin, name: "key").token}" })
      expect(response).to have_http_status(:forbidden)

      search(headers: {})
      expect(response).to have_http_status(:unauthorized)
    end
  end
end
