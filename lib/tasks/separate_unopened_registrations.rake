namespace :participants do
  # Inviting or importing an address Attend already knew used to register the
  # person's own record, so an event's staff saw their profile before they had
  # opened onboarding. New ones start on a participant of their own (see
  # Participant#take_over_registration!); this moves the ones made before. The
  # new record keeps the email and legal name, which staff already have on their
  # list; the person's other details stay with them. They can still open
  # onboarding from their invitation, and their dashboard lists it with or
  # without one. Safe to run again, and prints no names or addresses.
  #
  # Someone with no account keeps their oldest on the record it's on: that one
  # has nobody's details but the event's, and signing in for another event won't
  # claim it (see Participant.unclaimed_with_email).
  desc "Move registrations nobody has opened off the records of people known from elsewhere (dry run unless APPLY=1)"
  task separate_unopened_registrations: :environment do
    apply = ENV["APPLY"] == "1"
    moved = Hash.new(0)
    skipped = 0
    failed = []

    started = Registration::Transition.where(to_status: ParticipantEvent::STARTED_STATUSES).select(:participant_event_id)
    unopened = ParticipantEvent.joins(:participant)
      .where(status: %w[invited withdrawn rejected], onboarding_step: 0, onboarding_intro_seen_at: nil, code_of_conduct_accepted_at: nil)
      .where.not(id: started)
      .where(<<~SQL.squish)
        participants.user_id IS NOT NULL OR EXISTS (
          SELECT 1 FROM participant_events older
          WHERE older.participant_id = participant_events.participant_id
            AND (older.created_at, older.id) < (participant_events.created_at, participant_events.id)
        )
      SQL

    unopened.order(:created_at).pluck(:id).each do |id|
      ParticipantEvent.transaction do
        registration = ParticipantEvent.lock.find(id)
        owner = registration.participant

        # Onboarding looks for the account's email, so under any other address
        # they could no longer reach it.
        if owner.user && !owner.user.email.to_s.casecmp?(owner.email)
          skipped += 1
          next
        end

        if apply && registration.status.in?(%w[invited withdrawn rejected])
          registration.move_to_own_participant!
        end
        moved[registration.event_id] += 1
      end
    rescue ActiveRecord::RecordInvalid => e
      failed << "registration #{id}: #{e.record.errors.attribute_names.join(", ")}"
    end

    moved.sort_by { |_, count| -count }.each { |event_id, count| puts "event #{event_id}: #{count}" }
    puts "\n#{apply ? "Moved" : "Would move"} #{moved.values.sum} registration(s)."
    puts "Left #{skipped} whose record has a different email from their account." if skipped.positive?
    failed.each { |line| puts "Failed, unchanged: #{line}" }
    puts "Dry run — re-run with APPLY=1 to write changes." unless apply
  end
end
