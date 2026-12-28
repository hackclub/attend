# What the page tells Umami about itself (app/views/shared/_umami.html.erb).
module AnalyticsHelper
  # Sent in place of the page's <title>, which can hold a participant's name.
  # Grouping by controller and action is also what makes the numbers readable:
  # "admin/participants#show", not one row per person.
  def umami_page_name
    "#{controller_path}##{action_name}"
  end

  # Signed-in people are counted by their user id (no name or email), with a
  # broad kind of account. An admin impersonating someone isn't counted as
  # either of them.
  def umami_user
    return unless user_signed_in?
    return if respond_to?(:impersonating?) && impersonating?

    current_user
  end

  def umami_account_type(user)
    if user.global_admin? then "global_admin"
    elsif user.global_read_only? then "global_read_only"
    elsif user.admin? then "staff"
    else "member"
    end
  end
end
