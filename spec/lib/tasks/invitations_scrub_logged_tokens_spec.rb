require "rails_helper"
require "rake"

RSpec.describe "invitations:scrub_logged_tokens" do
  before(:all) { Rails.application.load_tasks unless Rake::Task.task_defined?("invitations:scrub_logged_tokens") }

  let(:invitations) { [ create(:invitation), create(:visa_letter_invitation) ] }

  def run(apply:)
    previous = ENV["APPLY"]
    ENV["APPLY"] = apply ? "1" : nil
    expect { Rake::Task["invitations:scrub_logged_tokens"].execute }.to output.to_stdout
  ensure
    ENV["APPLY"] = previous
  end

  # Everything stored about an invitation outside its own row.
  def stored(invitation)
    versions = PaperTrail::Version.where(item_type: invitation.class.name, item_id: invitation.id)
    logs = AuditLog.where(record_type: invitation.class.name, record_id: invitation.id)
    [ versions.pluck(:object, :object_changes), logs.pluck(:changed_fields, :metadata) ].to_s
  end

  it "keeps the token out of new versions and audit rows" do
    invitations.each do |invitation|
      invitation.update!(email: "moved.#{invitation.email}")
      changes = AuditLog.redact_sensitive_fields(invitation, { "token" => [ nil, invitation.token ], "email" => [ nil, invitation.email ] })
      AuditLog.log!(action: :record_create, record: invitation, changed_fields: changes)

      expect(stored(invitation)).to include(invitation.email)
      expect(stored(invitation)).not_to include(invitation.token)
    end
  end

  it "takes the token out of old copies, leaving the rest and the link itself, only when applied" do
    invitations.each do |invitation|
      serializer = PaperTrail.serializer
      # As they were written before the models skipped the token.
      PaperTrail::Version.create!(item_type: invitation.class.name, item_id: invitation.id, event: "update",
        object: serializer.dump("token" => invitation.token, "email" => "before@example.com"),
        object_changes: serializer.dump("token" => [ nil, invitation.token ], "email" => [ nil, "before@example.com" ]))
      AuditLog.log!(action: :record_create, record: invitation,
        changed_fields: { "token" => [ nil, invitation.token ], "email" => [ nil, "logged@example.com" ] })
    end

    run(apply: false)
    expect(invitations.map { |invitation| stored(invitation) }).to all(satisfy { |text| text.include?("token") })
    invitations.each { |invitation| expect(stored(invitation)).to include(invitation.token) }

    run(apply: true)
    invitations.each do |invitation|
      expect(stored(invitation)).not_to include(invitation.token)
      expect(stored(invitation)).to include("before@example.com", "logged@example.com")
      expect { invitation.reload }.not_to change(invitation, :token)
    end
  end
end
