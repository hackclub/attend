# Adds the per-connection privacy choices to the MCP OAuth consent screen: which
# events the client may reach, and whether its responses are anonymized.
#
# Toolchest's authorizations controller owns the grant/token dance, so this only
# brackets it — it loads the event list for the form, refuses a POST that asks
# for specific events without naming any, and writes McpConnectionSetting once
# the grant has actually been issued. Included from an initializer, the same way
# ToolchestRedirectFormAction is.
module ToolchestConnectionSettings
  extend ActiveSupport::Concern

  included do
    before_action :load_mcp_connection_settings, only: [ :new, :create ]
    before_action :require_mcp_event_selection, only: :create
    after_action :persist_mcp_connection_settings, only: :create
    after_action :end_earlier_mcp_approvals, only: :create
    after_action :email_mcp_approval, only: :create
    helper_method :mcp_return_address, :mcp_scope_ticked?
  end

  private

  def load_mcp_connection_settings
    return if @current_resource_owner.nil?

    @mcp_connection = McpConnectionSetting.find_by(
      application_id: @application&.id,
      resource_owner_id: current_resource_owner_id
    )
    @mcp_events = mcp_selectable_events
    # Re-authorizing is the only way to widen access, so the form starts from
    # what the connection already has rather than from wide open.
    @mcp_event_scope = params[:mcp_event_scope].presence ||
      (@mcp_connection&.restricted_to_events? ? "selected" : "all")
    @mcp_selected_event_ids = if params[:mcp_event_ids].present?
      Array(params[:mcp_event_ids]).map(&:to_s)
    else
      @mcp_connection&.restricted_to_events? ? @mcp_connection.events.pluck(:id).map(&:to_s) : []
    end
    @mcp_anonymize = if params.key?(:mcp_event_scope)
      ActiveModel::Type::Boolean.new.cast(params[:mcp_anonymize]).present?
    else
      @mcp_connection&.anonymize? || false
    end
  end

  # Where the browser goes after approving, for the consent screen's headline.
  # Unlike the name, which the app picked for itself, this can't be made up:
  # it is where the access actually ends up.
  def mcp_return_address
    McpConnectionMailer.return_address(params[:redirect_uri])
  end

  # Reading ordinary records starts ticked. Changing anything, and the
  # sensitive records, are for the user to add, unless they already gave them
  # to this connection.
  def mcp_scope_ticked?(scope)
    return @mcp_submitted_scopes.include?(scope) if @mcp_submitted_scopes

    ordinary = scope.end_with?(":read") && !toolchest_config.scopes[scope].to_s.include?("(sensitive)")
    ordinary || mcp_scopes_already_granted.include?(scope)
  end

  def mcp_scopes_already_granted
    @mcp_scopes_already_granted ||= Toolchest::OauthAccessToken
      .where(application: @application, resource_owner_id: current_resource_owner_id, revoked_at: nil)
      .where("expires_at IS NULL OR expires_at > ?", ToolchestRefreshWindow::REFRESH_TOKEN_LIFETIME.ago)
      .flat_map(&:scopes_array)
  end

  # Events the user could hand this client. Global admins can reach everything,
  # so their list is every event; everyone else sees the events they staff.
  def mcp_selectable_events
    user = @current_resource_owner
    return Event.none unless user.respond_to?(:assigned_events)

    scope = user.try(:global_admin?) ? Event.all : user.assigned_events
    scope.order(Arel.sql("starts_at DESC NULLS LAST"), :name)
  end

  # An empty allowlist would mean "no events", which is never what someone
  # ticking "only these events" meant to say. Send them back to the form.
  def require_mcp_event_selection
    return unless params[:mcp_event_scope] == "selected"
    return if permitted_mcp_event_ids.any?

    @mcp_settings_error = "Pick at least one event, or give access to all of them."
    # Offer everything the app asked for again, ticked as it was submitted.
    @mcp_submitted_scopes = requested_scopes
    params[:scope] = original_requested_scopes
    new
    render :new unless performed?
  end

  # Only rows the grant actually reached — a denial or a failed authorize_link?
  # check redirects with an error instead of a code, and must not save anything.
  def persist_mcp_connection_settings
    return unless mcp_approval_issued?

    settings = McpConnectionSetting.find_or_initialize_by(
      application_id: @application.id,
      resource_owner_id: current_resource_owner_id
    )
    event_ids = params[:mcp_event_scope] == "selected" ? permitted_mcp_event_ids : []
    anonymize = ActiveModel::Type::Boolean.new.cast(params[:mcp_anonymize]).present?

    if anonymize && !settings.anonymize?
      settings.anonymize = true
      settings.anonymize_enabled_at = Time.current
      settings.anonymize_enabled_by = "consent"
    elsif !anonymize
      settings.anonymize = false
      settings.anonymize_enabled_at = nil
      settings.anonymize_enabled_by = nil
    end

    # all_events flips last: the row can't validate as event-restricted until the
    # events it points at exist.
    settings.transaction do
      settings.all_events = true
      settings.save!
      settings.mcp_connection_events.where.not(event_id: event_ids).delete_all
      (event_ids - settings.mcp_connection_events.pluck(:event_id)).each do |event_id|
        settings.mcp_connection_events.create!(event_id: event_id)
      end
      settings.update!(all_events: event_ids.empty?)
    end
  rescue ActiveRecord::ActiveRecordError => e
    # The client already has its code by now; losing the settings row would
    # silently hand it wider access than the user asked for, so shout loudly.
    Rails.logger.error("[mcp] failed to save connection settings: #{e.class} - #{e.message}")
    Sentry.capture_exception(e) if defined?(Sentry)
    raise
  end

  # What was just approved replaces whatever this app was approved for before,
  # so leaving a scope out takes it away: tokens keep the scopes they were
  # issued with, and the app would otherwise go on using the old ones.
  def end_earlier_mcp_approvals
    return unless mcp_approval_issued?

    earlier = { application: @application, resource_owner_id: current_resource_owner_id, revoked_at: nil }
    grants = Toolchest::OauthAccessGrant.where(earlier)
    grants.where.not(id: grants.maximum(:id)).update_all(revoked_at: Time.current)
    Toolchest::OauthAccessToken.where(earlier).update_all(revoked_at: Time.current)
  end

  # So an approval nobody meant to give doesn't go unnoticed.
  def email_mcp_approval
    return unless mcp_approval_issued?

    McpConnectionMailer.with(
      user: @current_resource_owner,
      application: @application,
      redirect_uri: params[:redirect_uri],
      scopes: Toolchest::OauthAccessGrant.where(application: @application, resource_owner_id: current_resource_owner_id)
        .order(:id).last.scopes
    ).connected.deliver_later
  rescue StandardError => e
    Rails.logger.error("[mcp] failed to email about a new connection: #{e.class} - #{e.message}")
    Sentry.capture_exception(e) if defined?(Sentry)
  end

  def mcp_approval_issued?
    @application.present? && @current_resource_owner.present? &&
      response.redirect? && response.location.to_s.include?("code=")
  end

  # Never trust the posted ids: intersect them with the events this user could
  # actually delegate.
  def permitted_mcp_event_ids
    @permitted_mcp_event_ids ||= begin
      requested = Array(params[:mcp_event_ids]).map(&:to_s).compact_blank.uniq
      requested.any? ? mcp_selectable_events.where(id: requested).pluck(:id) : []
    end
  end
end
