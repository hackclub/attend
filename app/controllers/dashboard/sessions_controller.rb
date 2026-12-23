# "Sign out everywhere" in profile settings. Its own controller so that it
# stays open to people the rest of the dashboard isn't, such as anyone banned.
class Dashboard::SessionsController < ApplicationController
  before_action :authenticate_user!

  def destroy
    if impersonating?
      return redirect_to dashboard_profile_path, alert: "Stop impersonating first. To sign them out everywhere, use their user page."
    end

    current_user.end_all_sessions!
    sign_out(:user)
    redirect_to root_path, notice: "You're signed out everywhere."
  end
end
