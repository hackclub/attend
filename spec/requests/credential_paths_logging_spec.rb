require "rails_helper"

RSpec.describe "Logging requests whose path is a way in", type: :request do
  let(:log) { StringIO.new }

  around do |example|
    logger = ActiveSupport::Logger.new(log)
    Rails.logger.broadcast_to(logger)
    example.run
  ensure
    Rails.logger.stop_broadcasting_to(logger)
  end

  it "doesn't log a guardian's token, in the request line, the parameters or a redirect" do
    link = create(:guardian_participant_event, status: :completed)
    token = link.generate_invite_token!
    log.truncate(0)

    get guardian_portal_path(token: token)

    expect(response).to redirect_to(guardian_portal_confirmed_path(token: token))
    expect(log.string).to include('Started GET "/guardian/portal/[FILTERED]"', "Redirected to [FILTERED]")
    request_lines = log.string.lines.grep_v(/invite_token/) # SQL, at debug level only
    expect(request_lines.join).not_to include(token)
  end

  it "doesn't log a participant's invitation token" do
    get onboarding_path(invite: "example-invite")

    expect(log.string).to include("invite=[FILTERED]")
    expect(log.string.lines.grep(/Started|Parameters|Redirected/).join).not_to include("example-invite")
  end
end
