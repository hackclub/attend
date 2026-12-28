class Admin::DashboardController < Admin::BaseController
  include IncidentAuditVisibility

  global_page only: :index
  skip_before_action :set_current_event_from_session, only: [ :show, :integrations, :documents, :api_access, :update_integrations, :trigger_airtable_sync, :create_vote_event ]

  def index
    # The picker's "All events" link deselects the current event.
    set_current_event(nil) if params[:deselect].present?

    @events = policy_scope(Event)
      .includes(logo_attachment: :blob, event_series: { logo_attachment: :blob })
      .order(starts_at: :desc)
      .to_a

    # A single `starts_at DESC` put the event furthest in the future at the top
    # and buried the one running today at the bottom — and Postgres sorts NULLs
    # first on DESC, so undated drafts led the whole page. Live and upcoming
    # events read soonest-first; finished ones read most-recent-first.
    @completed_events, @current_events = @events.partition(&:completed?)
    @current_events.sort_by! { |event| [ event.starts_at ? 0 : 1, event.starts_at || Time.current ] }
    @completed_events.sort_by! { |event| -(event.ends_at || event.starts_at).to_i }

    # One grouped COUNT for the whole page; each row previously ran its own
    # COUNT-with-JOIN via event.participants.count
    @event_participant_counts = ParticipantEvent.where(event: @events).group(:event_id).count
    authorize Event, :index?
  end

  def show
    @event = Event.find_by!(slug: params[:slug])
    authorize @event, :show?

    set_current_event(@event)
    @events = Event.order(starts_at: :desc)

    load_dashboard_stats
    load_event_details
  end

  # The Integrations settings tab.
  def integrations
    @event = Event.find_by!(slug: params[:slug])
    authorize @event, :manage_integrations?

    set_current_event(@event)
    @events = Event.order(starts_at: :desc)
    load_event_api_tokens
    load_airtable_sync_status
  end

  # The Waivers & documents settings tab: DocuSeal waivers and custom documents.
  def documents
    @event = Event.find_by!(slug: params[:slug])
    authorize @event, :manage_integrations?

    set_current_event(@event)
  end

  # The API access settings tab: named tokens and the legacy key.
  def api_access
    @event = Event.find_by!(slug: params[:slug])
    authorize @event, :manage_integrations?

    set_current_event(@event)
    load_event_api_tokens
  end

  def trigger_airtable_sync
    @event = Event.find_by!(slug: params[:slug])
    authorize @event, :manage_integrations?

    if @event.airtable_sync_configured? && !@event.airtable_sync_owner_has_access?
      redirect_to admin_event_integrations_path(@event), alert: AIRTABLE_OWNER_LOST
    elsif @event.airtable_sync_configured?
      # "Sync Now" is a deliberate retry, so it also lifts a pause left by an
      # earlier failure — otherwise the scheduled job would skip this event and
      # the button would look like it did nothing. A sync that isn't paused is
      # left alone, so pressing the button can't reset the failure streak that
      # decides when someone is told it keeps failing.
      was_paused = @event.airtable_sync_paused?
      @event.resume_airtable_sync! if was_paused
      AirtableJobs::SyncAllJob.perform_later(@event.id)

      notice = if was_paused
        "Airtable sync resumed and triggered. It will complete shortly."
      else
        "Airtable sync triggered. It will complete shortly."
      end
      redirect_to admin_event_integrations_path(@event), notice: notice
    else
      redirect_to admin_event_integrations_path(@event), alert: "Airtable sync is not fully configured."
    end
  end

  def create_vote_event
    @event = Event.find_by!(slug: params[:slug])
    authorize @event, :manage_integrations?

    # Without a current event the audit row lands with a null event_id, which
    # hides it from every non-global admin's audit log.
    set_current_event(@event)

    result = Vote::EventLinker.new(@event).call
    redirect_to admin_event_integrations_path(@event),
      (result.linked? ? :notice : :alert) => result.message
  end

  def update_integrations
    @event = Event.find_by!(slug: params[:slug])
    authorize @event, :manage_integrations?

    set_current_event(@event)

    @event.assign_attributes(integration_params)

    if slack_channel_allowed? && @event.save
      # Pasting the token that is already saved changes nothing, except that
      # it takes over a sync that is held back because of who set it up.
      token_pasted = integration_params[:airtable_api_key].present?
      held_back = !@event.airtable_sync_owner_has_access? || !@event.airtable_sync_set_up_by_event_admin?
      airtable_saved = airtable_settings_saved? || (token_pasted && held_back)
      if airtable_saved
        @event.record_airtable_config_saver!(current_user, token_pasted: token_pasted)
        @event.resume_airtable_sync! if !@event.airtable_sync_configured? || @event.airtable_sync_owner_has_access?
      end

      if airtable_saved && @event.airtable_sync_configured? && !@event.airtable_sync_owner_has_access?
        redirect_to settings_tab_path, alert: "Integration settings updated. #{AIRTABLE_OWNER_LOST}"
      elsif airtable_saved && @event.airtable_sync_configured?
        AirtableJobs::SyncAllJob.perform_later(@event.id)
        redirect_to settings_tab_path, notice: "Integration settings updated. Airtable sync started."
      elsif documents_tab?
        redirect_to settings_tab_path, notice: "Waiver settings updated."
      else
        redirect_to settings_tab_path, notice: "Integration settings updated."
      end
    elsif documents_tab?
      render :documents, status: :unprocessable_entity
    else
      @events = Event.order(starts_at: :desc)
      load_event_api_tokens
      load_airtable_sync_status
      render :integrations, status: :unprocessable_entity
    end
  end

  private

  # Only a new channel is checked, and only once the rest of the form is
  # valid, as it asks Slack who's in it. An invalid form is left to save to refuse.
  def slack_channel_allowed?
    return true unless @event.will_save_change_to_slack_channel_id? && @event.valid?

    problem = EventSlackChannelCheck.new(@event, current_user).problem
    @event.errors.add(:slack_channel_id, problem) if problem
    problem.nil?
  end

  # Both the Integrations and the Waivers & documents tabs save through
  # update_integrations; the form says which one to go back to.
  def documents_tab?
    params[:tab] == "documents"
  end

  def settings_tab_path
    documents_tab? ? admin_event_documents_path(@event) : admin_event_integrations_path(@event)
  end

  # Revoking is permanent (rotate/destroy only find active tokens), so revoked
  # rows stay out of the list. The view reads only token columns, no associations.
  def load_event_api_tokens
    @event_api_tokens = @event.event_api_tokens.active.order(created_at: :desc)
    @webhook_endpoints = @event.webhook_endpoints.order(:created_at).to_a
    @webhook_deliveries = WebhookDelivery.where(webhook_endpoint: @webhook_endpoints)
      .includes(:webhook_endpoint).recent.limit(15).to_a
  end

  AIRTABLE_OWNER_LOST = "Airtable sync is off, because the account it uses belongs to someone who no longer " \
    "manages this event's integrations. Connect Airtable or save a new token to start it again.".freeze

  AIRTABLE_SETTINGS = %i[
    airtable_api_key
    airtable_base_id
    airtable_sync_source_id
    airtable_sync_table_id
  ].freeze

  # New or corrected credentials should sync right away rather than sitting
  # broken-looking until the next scheduled run.
  def airtable_settings_saved?
    AIRTABLE_SETTINGS.any? { |setting| @event.public_send("saved_change_to_#{setting}?") }
  end

  def load_airtable_sync_status
    @airtable_sync_configured = current_event.airtable_sync_configured?
    @airtable_synced_at = current_event.airtable_synced_at
    @airtable_sync_error = current_event.airtable_sync_error
    @airtable_sync_error_at = current_event.airtable_sync_error_at
    @airtable_sync_failures = current_event.airtable_sync_failures
    @airtable_sync_stale = current_event.airtable_sync_stale?
    @airtable_sync_paused = current_event.airtable_sync_paused?
    @airtable_sync_paused_at = current_event.airtable_sync_paused_at
    @airtable_owner_lost = @airtable_sync_configured && !current_event.airtable_sync_owner_has_access?
    @airtable_blank_columns = Airtable::SyncService::EVENT_ADMIN_COLUMNS if @airtable_sync_configured && !current_event.airtable_sync_set_up_by_event_admin?
    @airtable_config_owner = current_event.airtable_sync_owner if @airtable_sync_paused
    @airtable_participant_count = current_event.participant_events.active.count if @airtable_sync_configured
    @airtable_connection = current_event.airtable_connection
    @airtable_oauth_configured = Airtable::Oauth.new.configured?
    # Airtable only shows the bases ticked on its consent screen; the list is
    # empty when it couldn't be read at connect time, so don't guess then.
    @airtable_base_options = Array(@airtable_connection&.bases).map { |base| [ "#{base['name']} (#{base['id']})", base["id"] ] }
    if @airtable_base_options.any? && current_event.airtable_base_id.present? && @airtable_base_options.none? { |_, id| id == current_event.airtable_base_id }
      @airtable_base_options.unshift([ current_event.airtable_base_id, current_event.airtable_base_id ])
    end
    @airtable_base_not_granted = @airtable_connection.present? &&
      @airtable_connection.bases.any? &&
      current_event.airtable_base_id.present? &&
      !@airtable_connection.base_granted?(current_event.airtable_base_id)
  end

  def integration_params
    permitted = params.require(:event).permit(
      :docuseal_waiver_template_id,
      :docuseal_freedom_waiver_template_id,
      :freedom_waivers_enabled,
      :guardian_invites_locked,
      :slack_channel_id,
      :github_linking,
      :itch_linking,
      :github_help_url,
      :itch_help_url,
      :airtable_api_key,
      :airtable_sync_endpoint_url,
      :airtable_base_id,
      :airtable_sync_source_id,
      :airtable_sync_table_id
    )
    # The saved token is never echoed back into the form, so a blank field
    # means "keep it", not "delete it".
    permitted.delete(:airtable_api_key) if permitted[:airtable_api_key].blank?
    permitted
  end

  def load_dashboard_stats
    @participant_events = current_event.participant_events.includes(:participant, :safeguarding_info)
    # Withdrawn and rejected people still appear in the status breakdown below,
    # but they are not part of the headcount or of anything derived from it.
    @active_participant_events = @participant_events.active

    @total_participants = @active_participant_events.count
    @status_counts = @participant_events.group(:status).count
    @display_status_counts = ParticipantEvent.display_counts_from(@status_counts)
    @pending_invitations_count = current_event.invitations.pending.count

    # Travel stats
    @travel_stats = compute_travel_stats

    # Consent stats
    @consent_stats = compute_consent_stats

    # Incidents
    visible_incidents = policy_scope(current_event.incidents)
    @open_incidents_count = visible_incidents.open_incidents.count
    @recent_incidents = visible_incidents
      .includes(participant_event: :participant, reported_by: [])
      .order(created_at: :desc)
      .limit(5)

    # High support participants (materialized: the view reads it five times).
    # nil for anyone who can't see safeguarding records, and the page then
    # shows neither the count nor the names.
    if policy(current_event).view_safeguarding?
      @high_support_participants = @active_participant_events
        .joins(:safeguarding_info)
        .where(safeguarding_infos: { high_support_flag: true })
        .includes(:participant)
        .to_a
    end

    # Recent activity. Incident rows go through the same filter the audit log
    # applies: "Create Incident, 3 minutes ago, <reporter>" still gives away an
    # incident this viewer isn't allowed to open.
    activity = AuditLog.where(event: current_event)
    activity = exclude_hidden_incident_logs(activity) unless current_user.global_admin?
    @recent_activity = activity
      .includes(:actor)
      .order(created_at: :desc)
      .limit(8)

    # Event timeline info
    @event_status = compute_event_status

    # Staff count
    @staff_count = current_event.event_role_assignments.count
  end

  def compute_travel_stats
    travels = Travel.joins(:participant_event)
      .merge(@active_participant_events.unscope(:includes))
    inbound_travels = travels.where(direction: :inbound)
    outbound_travels = travels.where(direction: :outbound)

    inbound_count = inbound_travels.count
    outbound_count = outbound_travels.count

    {
      inbound_complete: inbound_count,
      outbound_complete: outbound_count,
      missing_inbound: @total_participants - inbound_count,
      missing_outbound: @total_participants - outbound_count,
      arriving_today: inbound_travels.joins(:travel_legs)
        .where("DATE(travel_legs.arrival_time) = ?", Date.current)
        .distinct.count,
      departing_today: outbound_travels.joins(:travel_legs)
        .where("DATE(travel_legs.departure_time) = ?", Date.current)
        .distinct.count
    }
  end

  def compute_consent_stats
    consents = Consent.joins(:participant_event)
      .merge(@active_participant_events.unscope(:includes))

    {
      total: consents.count,
      signed: consents.signed.count,
      pending: consents.where(status: [ :pending, :sent, :viewed ]).count,
      waivers_signed: consents.where(consent_type: :waiver, status: :signed).count,
      waivers_pending: consents.where(consent_type: :waiver).where.not(status: :signed).count
    }
  end

  def compute_event_status
    now = Time.current
    event = current_event

    if event.starts_at.nil? || event.ends_at.nil?
      { phase: :draft, label: "Dates not set", color: "gray" }
    elsif now < event.starts_at
      days_until = (event.local_start_date - event.local_today).to_i
      if days_until <= 0
        { phase: :starting, label: "Starts today!", color: "green" }
      elsif days_until == 1
        { phase: :upcoming, label: "Starts tomorrow", color: "blue" }
      elsif days_until <= 7
        { phase: :upcoming, label: "#{days_until} days away", color: "blue" }
      else
        { phase: :planning, label: "#{days_until} days away", color: "gray" }
      end
    elsif now.between?(event.starts_at, event.ends_at)
      { phase: :active, label: "Event in progress", color: "green" }
    else
      { phase: :ended, label: "Event ended", color: "gray" }
    end
  end

  def load_event_details
    @event_role_assignments = current_event.event_role_assignments.includes(:user).order("users.email")
  end
end
