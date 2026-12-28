require "rails_helper"

RSpec.describe "Dashboard letters", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:user) { create(:user) }
  let(:participant) { create(:participant, user: user, date_of_birth: 18.years.ago - 1.day) }
  let(:registration) do
    complete_registration(create(:participant_event, participant: participant))
  end

  before { sign_in user }

  it "offers the school excuse letter and the invitation letter with the entry ticket" do
    get dashboard_event_path(registration)

    expect(response.body).to include(dashboard_download_excuse_letter_path(registration), dashboard_download_invitation_letter_path(registration))

    get dashboard_download_invitation_letter_path(registration)
    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("application/pdf")
    expect(response.headers["Content-Disposition"]).to include("invitation-letter.pdf")
  end

  it "only gives an invitation letter once the registration is complete" do
    registration.update!(status: :in_progress)

    get dashboard_download_invitation_letter_path(registration)

    expect(response).to redirect_to(dashboard_path)
    expect(flash[:alert]).to eq("Your invitation letter is available once your registration is complete.")
  end

  it "only gives a ticket, an excuse letter or a wallet pass once the registration is complete" do
    get dashboard_download_ticket_path(registration)
    expect(response.media_type).to eq("application/pdf")
    get dashboard_download_excuse_letter_path(registration)
    expect(response.media_type).to eq("application/pdf")

    registration.set_by_staff!(:rejected)

    get dashboard_download_ticket_path(registration)
    expect(response).to redirect_to(dashboard_path)
    get dashboard_download_excuse_letter_path(registration)
    expect(response).to redirect_to(dashboard_path)
    get dashboard_google_wallet_path(registration)
    expect(response).to have_http_status(:forbidden)
  end

  it "leaves the invitation letter out when the series hides it" do
    series = create(:event_series)
    registration.event.update!(event_series: series)
    series.update!(hide_invitation_letter: true)

    get dashboard_event_path(registration)
    expect(response.body).to include(dashboard_download_excuse_letter_path(registration))
    expect(response.body).not_to include(dashboard_download_invitation_letter_path(registration))

    get dashboard_download_invitation_letter_path(registration)
    expect(response).to redirect_to(dashboard_event_path(registration))
    expect(flash[:alert]).to eq("This event doesn't offer an invitation letter.")
  end

  it "leaves the invitation letter out when a standalone event hides it" do
    expect(registration.event.event_series).to be_nil
    registration.event.update!(hide_invitation_letter: "1")

    get dashboard_event_path(registration)
    expect(response.body).to include(dashboard_download_excuse_letter_path(registration))
    expect(response.body).not_to include(dashboard_download_invitation_letter_path(registration))

    get dashboard_download_invitation_letter_path(registration)
    expect(response).to redirect_to(dashboard_event_path(registration))
    expect(flash[:alert]).to eq("This event doesn't offer an invitation letter.")
  end
end
