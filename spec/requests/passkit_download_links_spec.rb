require "rails_helper"

RSpec.describe "Apple Wallet download links", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:participant_event) { create(:participant_event) }

  # Real signing needs the Apple certificates, which the test env lacks.
  before do
    allow_any_instance_of(Passkit::Generator).to receive(:sign_manifest)
    complete_registration(participant_event)
  end

  def path_for(payload) = "/passkit/api/v1/passes/#{payload}"

  it "download the pass of the registration they were made for" do
    get URI.parse(Passkit::UrlGenerator.new(Passkit::EventTicket, participant_event).ios).path

    expect(response).to have_http_status(:ok)
    expect(Passkit::Pass.sole).to have_attributes(klass: "Passkit::EventTicket", generator: participant_event)
  end

  it "stop working after 30 days" do
    path = path_for(Passkit::PayloadGenerator.encrypted(Passkit::EventTicket, participant_event))

    travel 31.days do
      get path
      expect(response).to have_http_status(:not_found)
    end
  end

  it "are refused when altered or made any other way" do
    payload = Passkit::PayloadGenerator.encrypted(Passkit::EventTicket, participant_event)
    unsigned = Passkit::UrlEncrypt.encrypt(
      valid_until: 1.day.from_now, generator_class: "ParticipantEvent", generator_id: participant_event.id,
      pass_class: "Passkit::EventTicket", collection_name: nil
    )

    [ payload.sub(/\A./) { |char| char == "A" ? "B" : "A" }, unsigned, participant_event.signed_id,
      participant_event.signed_id(purpose: :something_else) ].each do |other|
      get path_for(other)
      expect(response).to have_http_status(:not_found)
    end
    expect(Passkit::Pass.count).to eq(0)
  end

  it "can't be made for anything but a registration's ticket" do
    expect { Passkit::PayloadGenerator.encrypted(Passkit::EventTicket, participant_event.participant) }.to raise_error(ArgumentError)
    expect { Passkit::PayloadGenerator.encrypted(Passkit::EventTicket, participant_event, :scans) }.to raise_error(ArgumentError)
  end
end
