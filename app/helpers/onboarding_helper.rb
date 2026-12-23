module OnboardingHelper
  def step_status_class(step_index, current_step_index, completed_step_index)
    if step_index < current_step_index
      "completed"
    elsif step_index == current_step_index
      "current"
    elsif step_index <= completed_step_index
      "available"
    else
      "locked"
    end
  end

  # A guardian's number as the participant's own pages show it. A guardian
  # other registrations also link to may have given it somewhere else, so only
  # the end of the number shows, enough to recognise it by.
  def guardian_phone_for_participant(guardian_participant_event)
    guardian = guardian_participant_event.guardian
    phone = guardian&.phone.presence
    return phone if phone.nil? || !guardian.linked_outside?(guardian_participant_event.participant_event)

    "ending in #{phone.last(2)}"
  end
end
