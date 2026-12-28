require "rails_helper"

RSpec.describe DocusealJobs::ArchiveSubmissionJob, type: :job do
  include ActiveJob::TestHelper

  let(:client) { instance_double(Docuseal::Client) }

  before { allow(Docuseal::Client).to receive(:new).with(host: "https://old.example.com").and_return(client) }

  it "archives the form on the server it was issued from" do
    expect(client).to receive(:archive_submission).with("sub_old")

    described_class.perform_now("sub_old", "https://old.example.com")
  end

  it "tries again when DocuSeal can't be reached" do
    allow(client).to receive(:archive_submission).and_raise(Faraday::TimeoutError)

    expect { described_class.perform_now("sub_old", "https://old.example.com") }
      .to have_enqueued_job(described_class).with("sub_old", "https://old.example.com")
  end

  it "stops when the form is already gone" do
    allow(client).to receive(:archive_submission).and_raise(Docuseal::NotFoundError)

    expect { described_class.perform_now("sub_old", "https://old.example.com") }
      .not_to have_enqueued_job(described_class)
  end
end
