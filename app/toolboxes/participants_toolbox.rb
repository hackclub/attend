class ParticipantsToolbox < ApplicationToolbox
  tool "Search participants by name or email, restricted to events you can access.",
    access: :read, scope: "participants:read" do
    param :query, :string, "Name or email; every word must match, ignoring case, accents and small typos, best matches first"
    param :event_id, :string, "Restrict to a single event", optional: true
    param :event_slug, :string, "Restrict to a single event by slug", optional: true
    param :limit, :integer, "Max results (default 25, max 100)", optional: true, default: 25
  end
  def search
    scope = accessible_participants
    if (event = resolve_optional_event)
      scope = scope.where(id: event.participant_events.select(:participant_id))
    end
    limit = params[:limit].to_i.clamp(1, 100)
    participants = matching_query(scope, params[:query].to_s).limit(limit).to_a
    render json: {
      count: participants.size,
      participants: participants.map { |p| serialize_participant(p) }
    }
  end

  tool "Show one participant's profile and every event they're registered for.",
    access: :read, scope: "participants:read" do
    param :participant_id, :string, "Participant ID"
  end
  def show
    @participant = accessible_participants.find(params[:participant_id])
    render json: serialize_participant(@participant, full: true)
  end

  tool "Update a participant's contact and profile details.", access: :write, scope: "participants:write" do
    param :participant_id, :string, "Participant ID"
    param :preferred_name, :string, "Preferred name", optional: true
    param :legal_first_name, :string, "Legal first name (as on waivers)", optional: true
    param :legal_last_name, :string, "Legal last name (as on waivers)", optional: true
    param :date_of_birth, :string, "Date of birth, YYYY-MM-DD", optional: true
    param :email, :string, "Primary email", optional: true
    param :phone, :string, "Phone number", optional: true
    param :pronouns, :string, "Pronouns", optional: true
    param :tshirt_size, :string, "T-shirt size", optional: true
    param :city, :string, "City", optional: true
    param :state, :string, "State/region", optional: true
    param :country_of_residence, :string, "Country of residence", optional: true
  end
  def update
    @participant = accessible_participants.find(params[:participant_id])
    editable = editable_registrations!
    # Same fields as the admin participant edit form. Date of birth is PII, so
    # roles that can't read it can't write it either: one and the same event has
    # to allow both.
    permitted = %i[preferred_name legal_first_name legal_last_name date_of_birth email phone pronouns tshirt_size
      city state country_of_residence]
    pii = global_admin? || editable.any? { |registration| view_registration_pii?(registration) }
    permitted -= SensitiveFields.restricted_names(Participant).map(&:to_sym) unless pii
    guard = ParticipantEmailGuard.for_user(current_user, within: permitted_event_ids)
    refusal = guard.refusal(@participant, params[:email])
    halt error: "Email #{refusal}" if refusal
    @participant.assign_attributes(params.permit(*permitted).to_h)
    refused = guard.refused_identity_fields(@participant)
    halt error: "#{refused.to_sentence} #{guard.identity_refusal(@participant)}" if refused.any?
    @participant.save!
    render json: serialize_participant(@participant, full: true)
  end

  private

  # Participants reachable through the events whose participants this call may see.
  def accessible_participants
    return Participant.all if current_user.global_admin? && permitted_event_ids.nil?

    Participant.where(id: ParticipantEvent.where(event_id: participant_viewer_events.select(:id))
                                          .select(:participant_id))
  end

  # An anonymized connection never sees names or emails, so its search mustn't
  # confirm guesses at them either: emails don't match at all, and names only
  # when given whole, not letter by letter.
  def matching_query(scope, query)
    if anonymized?
      return scope.where(
        "LOWER(legal_first_name) = :q OR LOWER(legal_last_name) = :q OR LOWER(preferred_name) = :q OR " \
        "LOWER(CONCAT_WS(' ', legal_first_name, legal_last_name)) = :q OR " \
        "LOWER(CONCAT_WS(' ', preferred_name, legal_last_name)) = :q", q: query.downcase.squish
      )
    end

    # An empty query lists everyone this call can see, as it always has.
    return scope if query.blank?

    scope.trigram_search_ranked(query)
  end

  # A participant has no event of their own, so editing one takes a registration
  # of theirs, on an event this call may see, that the user may edit as staff.
  # Returns those registrations. A global admin needs none.
  def editable_registrations!
    return [] if global_admin?

    registrations = @participant.participant_events.where(event_id: participant_viewer_events.select(:id)).includes(:event)
    editable = registrations.select do |registration|
      # The policy judges a registration against the event being worked on.
      Current.set(event: registration.event) { Pundit.policy!(current_user, registration).staff_update? }
    end
    raise Pundit::NotAuthorizedError if editable.empty?

    # The audit row is filed under the event that allowed the change.
    Current.event = editable.first.event
    editable
  end

  def resolve_optional_event
    return nil if params[:event_id].blank? && params[:event_slug].blank?

    event = current_event
    halt error: "You don't have access to that event." unless event && current_user.can_view_participants?(event)
    halt error: out_of_connection_scope(event) unless connection_permits_event?(event)
    event
  end

  def serialize_participant(p, full: false)
    base = {
      id: p.id,
      name: participant_name(p),
      legal_name: person_name([ p.legal_first_name, p.legal_last_name ].join(" ")),
      email: p.email,
      pronouns: p.pronouns,
      # Only opted-in participants have a public profile; nil means there is no
      # shareable profile link, not that you should guess a slug.
      public_profile_url: public_profile_url(p)
    }
    return base unless full

    pii = view_participant_pii?(p)
    base.merge(
      **SensitiveFields.visible(Participant, { phone: p.phone }, pii: pii),
      slack_user_id: p.slack_user_id,
      tshirt_size: p.tshirt_size,
      **SensitiveFields.visible(Participant, { date_of_birth: p.date_of_birth, city: p.city, state: p.state,
                                               country_of_residence: p.country_of_residence }, pii: pii),
      registrations: p.participant_events
        .where(current_user.global_admin? && permitted_event_ids.nil? ? {} : { event_id: participant_viewer_events.select(:id) })
        .includes(:event).map { |pe|
          { participant_event_id: pe.id, event: pe.event.name, event_slug: pe.event.slug,
            status: pe.status, url: registration_url(pe) }
        }
    )
  end
end
