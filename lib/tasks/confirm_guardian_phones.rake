namespace :guardian_phones do
  desc <<~DESC
    Mark phone numbers confirmed for guardians who worked through their portal
    before confirmations were kept, so signing in to the portal center by phone
    goes on working for them. Without it they can still sign in by email.

    Only guardians whose registrations are all at one event, and never a number
    that is also the participant's. Safe to run again. Dry run unless APPLY=1.
  DESC
  task backfill_confirmations: :environment do
    links = GuardianParticipantEvent.joins(:guardian).where(phone_confirmed_at: nil).where.not(accepted_at: nil)
      .where.not(guardians: { phone: nil })
    confirmed = 0

    links.includes(:guardian, participant_event: [ :participant, :event ]).find_each do |link|
      next if link.guardian.phone == link.participant_event.participant.phone
      next if link.guardian.events_other_than(link.participant_event.event).exists?

      confirmed += 1
      link.update_columns(phone_confirmed_at: link.accepted_at) if ENV["APPLY"] == "1"
    end

    puts "#{ENV["APPLY"] == "1" ? "Confirmed" : "Would confirm"} #{confirmed} guardian phone number(s)."
  end
end
