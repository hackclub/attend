FactoryBot.define do
  # A paired check-in reader. Call issue_token! for a token to send.
  factory :reader do
    event
    sequence(:name) { |n| "Door #{n}" }
    paired_at { Time.current }
    # Global admins can change every event, so the reader is never suspended
    # unless a spec makes it so.
    operator { association :user, global_role: "global_admin" }
    paired_by { operator }
    scan_context { event.scan_contexts.find_by(checks_in: true) }
    hardware { "proxmobil3" }
    sequence(:serial) { |n| "pm3-#{n.to_s.rjust(6, '0')}" }
  end
end
