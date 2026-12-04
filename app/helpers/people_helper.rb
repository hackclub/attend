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

  # The latest background check on file, as a status flag. Global admins only.
  def background_check_flag(check)
    return cs_status(:stopped, "None on file") if check.nil?

    case check.state
    when "clear" then cs_status(:success, "Clear")
    when "expiring" then cs_status(:warning, "Clear, expires #{l(check.expires_on, format: :short)}")
    when "expired" then cs_status(:error, "Expired")
    when "consider" then cs_status(:warning, "Needs review")
    when "in_progress" then cs_status(:in_progress, "In progress")
    else cs_status(:stopped, "Canceled")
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
