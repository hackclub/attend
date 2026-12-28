require "rails_helper"

RSpec.describe "Asking for a fresh guardian link", type: :request do
  include ActiveJob::TestHelper

  let(:event) { create(:event, name: "Example Jam") }
  let(:participant_event) do
    create(:participant_event, event: event, status: :awaiting_guardian,
      participant: create(:participant, legal_first_name: "Zebedee", legal_last_name: "Sampleton"))
  end
  let(:guardian) { create(:guardian, email: "parent@example.com") }
  let(:link) { create(:guardian_participant_event, guardian: guardian, participant_event: participant_event) }
  let(:token) { link.generate_invite_token! }

  # The hourly limit lives in Rails.cache, which is a null store in tests.
  around do |example|
    original = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    example.run
  ensure
    Rails.cache = original
  end

  before do
    token
    link.update!(invite_token_sent_at: 8.days.ago)
  end

  def ask
    post guardian_portal_fresh_link_path(token: token)
  end

  it "opens nothing from an expired link, sends nothing for just looking, and names nobody" do
    expect { get guardian_portal_path(token: token) }.not_to have_enqueued_mail

    expect(response).to have_http_status(:not_found)
    expect(response.body).to include("This link has expired", guardian_portal_fresh_link_path(token: token))
    expect(response.body).not_to include("parent@example.com", "Zebedee", "Sampleton", "Example Jam")
  end

  it "sends a new link to the address on file when asked, and keeps the old one dead" do
    perform_enqueued_jobs { ask }

    expect(response).to redirect_to(guardian_portal_center_path)
    follow_redirect!
    expect(response.body).to include("sent a fresh link to the contact details we hold")
    expect(response.body).not_to include("parent@example.com", "Zebedee", "Example Jam")

    mail = ActionMailer::Base.deliveries.last
    new_token = link.reload.invite_token
    expect(mail.to).to eq([ "parent@example.com" ])
    expect(mail.text_part.body.decoded).to include("/guardian/portal/#{new_token}")
    expect(new_token).not_to eq(token)

    get guardian_portal_path(token: token)
    expect(response).to have_http_status(:not_found)
    get guardian_portal_path(token: new_token)
    expect(response).to have_http_status(:ok)
  end

  it "sends one email however often the button is pressed" do
    expect { 3.times { ask } }.to have_enqueued_mail(GuardianMailer, :fresh_link).once
  end

  it "sends nothing, and says the same, when there is nothing to send" do
    ask_and_expect_nothing = lambda do |asked|
      expect { post guardian_portal_fresh_link_path(token: asked) }.not_to have_enqueued_mail
      expect(response).to redirect_to(guardian_portal_center_path)
      expect(flash[:notice]).to eq(GuardianFreshLinksController::SENT_NOTICE)
    end

    ask_and_expect_nothing.call("no-such-link")

    %i[withdrawn rejected].each do |status|
      participant_event.update_columns(status: status)
      ask_and_expect_nothing.call(token)
    end

    participant_event.update_columns(status: "awaiting_guardian")
    allow_any_instance_of(Event).to receive(:emails_paused?).and_return(true)
    ask_and_expect_nothing.call(token)
  end

  it "sends nothing for a link that was revoked" do
    link.update!(invite_token_sent_at: nil)

    expect { ask }.not_to have_enqueued_mail
  end
end
