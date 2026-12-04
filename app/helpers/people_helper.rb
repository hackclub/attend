module PeopleHelper
  # Whether someone's staff profile is all there, as a status flag. Says
  # nothing of what's in it, so it's safe wherever staff are listed.
  def staff_profile_flag(profile)
    if profile.nil?
      cs_status(:stopped, "Not started")
    elsif profile.completed_at.present?
      cs_status(:success, "Complete")
    else
      cs_status(:warning, "Incomplete")
    end
  end

  # "3 events · 1 series · volunteer at 2", from the counts the people
  # directory loads for the page.
  def person_roles_summary(person)
    parts = []
    parts << pluralize(@event_role_counts[person.id], "event") if @event_role_counts[person.id]
    parts << "#{pluralize(@series_role_counts[person.id], "series", plural: "series")} team" if @series_role_counts[person.id]
    parts << "volunteer at #{@volunteer_counts[person.id]}" if @volunteer_counts[person.id]
    parts.presence&.join(" · ") || tag.span("None", class: "cs-muted")
  end
end
