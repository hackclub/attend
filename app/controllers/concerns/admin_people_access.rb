# The People section of the console: staff profiles, declarations and the
# rest of what Hack Club holds about the adults who work its events. Global
# admins only, and never tied to an event.
module AdminPeopleAccess
  extend ActiveSupport::Concern

  included do
    global_page
    before_action :require_global_admin
  end

  private

  def require_global_admin
    return if current_user.global_admin?

    redirect_to admin_root_path, alert: "Only global admins can see staff profiles."
  end
end
