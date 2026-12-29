module Admin
  class EventSeriesController < BaseController
    global_page
    before_action :set_series, only: [ :show, :dashboard, :edit, :update, :send_held_invitations ]

    def index
      authorize EventSeries, :index?
      @series_list = policy_scope(EventSeries).order(:name)
    end

    # The page shell: the header and the series' own details. Everything that
    # tallies registrations (the funnel, chase list, events table and map)
    # can take seconds on a cold cache for a large series, so it loads into
    # the page afterwards from #dashboard.
    def show
      authorize @series
      load_dashboard
    end

    def dashboard
      authorize @series, :show?
      load_dashboard
      @event_rows = @dashboard.event_rows
      paginate_event_rows
      render layout: false
    end

    # The series HQ button: every event that is holding onboarding
    # invitations, or has some recorded but unsent, sends them now and stops
    # holding. Events with nothing held are left alone.
    def send_held_invitations
      authorize @series

      events = @series.events.select { |event| event.onboarding_invites_held? || event.invitations.held.exists? }
      count = Invitation.where(event_id: events.map(&:id)).held.count
      events.each(&:release_onboarding_invites!)
      @record = @series

      if events.empty?
        redirect_to admin_series_path(@series), notice: "No held invitations to send."
      else
        redirect_to admin_series_path(@series),
          notice: "Sending #{helpers.pluralize(count, 'held invitation')} across #{helpers.pluralize(events.size, 'event')}. New participants on those events will be emailed as they're added."
      end
    end

    def new
      @series = EventSeries.new
      authorize @series
    end

    def create
      @series = EventSeries.new(series_params)
      authorize @series

      if @series.save
        redirect_to admin_series_path(@series), notice: "#{@series.name} created! Add members so they can start making events."
      else
        render :new, status: :unprocessable_entity
      end
    end

    def edit
      authorize @series
    end

    def update
      authorize @series

      if @series.update(series_params)
        # Each box on the General tab saves on its own, so those saves stay
        # on the tab; anything else goes back to the series.
        redirect_to (params[:tab] == "general" ? edit_admin_series_path(@series) : admin_series_path(@series)), notice: "Series updated."
      else
        render :edit, status: :unprocessable_entity
      end
    end

    private

    EVENTS_PER_PAGE = 20

    # The events table pages through the dashboard's rows in memory rather than
    # querying: every row is already built for the map, chase list and funnel,
    # so filtering them costs nothing extra.
    def paginate_event_rows
      @events_search = params[:events_search].to_s.strip
      rows = @event_rows
      if @events_search.present?
        term = @events_search.downcase
        rows = rows.select do |row|
          event = row[:event]
          [ event.name, event.location_city, event.location_country ].compact.any? { |value| value.downcase.include?(term) }
        end
      end

      @events_total_count = rows.length
      @events_total_pages = [ (@events_total_count.to_f / EVENTS_PER_PAGE).ceil, 1 ].max
      @events_page = (params[:events_page] || 1).to_i.clamp(1, @events_total_pages)
      @events_per_page = EVENTS_PER_PAGE
      @paged_event_rows = rows.slice((@events_page - 1) * EVENTS_PER_PAGE, EVENTS_PER_PAGE) || []
    end

    # scan_contexts and custom_documents are preloaded because the dashboard's
    # single pass over participants asks every event whether it records
    # check-ins and which documents apply — per event, not per participant.
    def load_dashboard
      @events = SeriesDashboard.order_events(
        @series.events
          .includes(:scan_contexts, :custom_documents, logo_attachment: :blob, event_series: { logo_attachment: :blob })
          .to_a
      )

      @dashboard = SeriesDashboard.new(@series, events: @events, user: current_user)
    end

    def set_series
      @series = EventSeries.find_by!(slug: params[:slug])
    end

    def series_params
      permitted = params.require(:event_series).permit(
        :name, :slug, :description, :contact_email, :logo, :banner,
        :registration_note, :address_note, :tshirt_note, :hide_privacy_notes, :hide_invitation_letter, :emails_paused,
        :github_linking, :itch_linking, :github_help_url, :itch_help_url,
        brand: BrandTheme::FIELDS
      )
      # Global admins only, as on an event (Admin::EventsController#event_params).
      permitted = permitted.except(:emails_paused) unless current_user.global_admin?
      permitted
    end
  end
end
