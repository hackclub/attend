# Tells people who can't use MCP so on Attend itself. Toolchest would send them
# to the client's redirect_uri with an access_denied error, but anyone can
# register a client, so that made a link to Attend's sign-in host lead
# participants to whatever site its author picked.
module ToolchestStaffOnlyConsent
  extend ActiveSupport::Concern

  included do
    before_action :require_mcp_staff, only: [ :new, :create ]
  end

  private

  def require_mcp_staff
    return if toolchest_config.authorize_link?(@current_resource_owner)

    render :staff_only, status: :forbidden
  end
end
