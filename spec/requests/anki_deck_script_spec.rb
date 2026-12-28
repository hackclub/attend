require "rails_helper"

RSpec.describe "script/anki_deck.rb", type: :request, fiat_registrations: true do
  include ActiveSupport::Testing::TimeHelpers

  let(:event) { create(:event) }

  before do
    stub_const("ARGV", [])
    load Rails.root.join("script/anki_deck.rb")
    participant = create(:participant)
    participant.headshot.attach(io: File.open(file_fixture("headshot.png")), filename: "headshot.png", content_type: "image/png")
    create(:participant_event, event: event, participant: participant, status: :complete)
  end

  def run_script
    output = StringIO.new
    original, $stdout = $stdout, output
    [ AnkiDeck.run!(event.slug), output.string ]
  ensure
    $stdout = original
  end

  it "prints a download link that stops working after a few minutes" do
    result, output = run_script
    path = URI(result[:url]).request_uri

    expect(output).to include(result[:url])
    get path
    expect(response).to have_http_status(:ok)

    travel 11.minutes do
      get path
      expect(response).to have_http_status(:not_found)
    end
  end

  it "prints no lasting reference to the file, and deletes it within the hour" do
    result, output = run_script

    expect(output).not_to include(result[:blob].signed_id)
    expect(output).to include(result[:blob].id.to_s)
    expect(ActiveStorage::PurgeJob).to have_been_enqueued.with(result[:blob]).at(be_within(1.minute).of(1.hour.from_now))
  end
end
