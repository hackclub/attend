class SafeguardingToolbox < ApplicationToolbox
  # The safeguarding tab of the admin participant page: support flags, who may
  # collect someone, and who to call. Event admins and safeguarding leads only.
  # Incidents have their own toolbox.

  include ToolInput
  include TypedText

  FIELDS = %i[high_support_flag high_support_notes freedom_waiver_granted can_leave_unaccompanied
    authorized_pickup_adults other_instructions].freeze
  # SafeguardingInfo turns these back on for anyone who doesn't need a guardian.
  ADULT_DEFAULTS = %i[freedom_waiver_granted can_leave_unaccompanied].freeze

  tool "Show a participant's safeguarding information: high support flag and notes, whether they may leave alone or have a " \
       "freedom waiver, who may collect them, how they like to engage, and their emergency contacts. Event admins and " \
       "safeguarding leads only. For guardians, use participant_events_guardians.",
    access: :read, scope: "safeguarding:read" do
    param :participant_event_id, :string, "ParticipantEvent ID"
  end
  def show
    load_participant_event!
    authorize! @participant_event, :view_safeguarding?

    participant = @participant_event.participant
    contacts = EmergencyContact.for_registration(@participant_event).by_priority.includes(:guardian)
    render json: {
      participant_event_id: @participant_event.id,
      name: participant_name(participant),
      url: registration_url(@participant_event, page: :safeguarding),
      requires_guardian: @participant_event.requires_guardian?,
      # nil when nobody has recorded anything yet.
      safeguarding: @participant_event.safeguarding_info&.then { |info| serialize_info(info) },
      engagement_preference: participant.engagement_preference,
      engagement_notes: participant.engagement_notes,
      emergency_contacts: contacts.map { |contact| serialize_contact(contact) }
    }
  end

  tool "Update a participant's safeguarding information, creating it if there is none. Event admins and safeguarding leads " \
       "only. Only what you pass changes; an empty string clears a text field. Emails nobody. freedom_waiver_granted " \
       "normally follows what the guardian chose when signing: setting it here overrides that without changing the signed " \
       "document, so only do it when a person has confirmed the guardian's decision.",
    access: :write, scope: "safeguarding:write" do
    param :participant_event_id, :string, "ParticipantEvent ID"
    param :high_support_flag, :boolean, "Needs additional support", optional: true
    param :high_support_notes, :string, "What support they need", optional: true
    param :can_leave_unaccompanied, :boolean, "May leave the venue without supervision. Always on for adults", optional: true
    param :freedom_waiver_granted, :boolean, "Guardian allows independent movement. Always on for adults; only for events that use freedom waivers", optional: true
    param :authorized_pickup_adults, :string, "Names and contact details of adults who may collect them", optional: true
    param :other_instructions, :string, "Other safeguarding instructions", optional: true
  end
  def update
    load_participant_event!
    authorize! @participant_event, :update_safeguarding?

    attributes = passed(*FIELDS)
    require_changes!(attributes)
    check_booleans!(attributes, SafeguardingInfo)
    refuse_unusable_flags!(attributes)

    info = @participant_event.safeguarding_info || @participant_event.build_safeguarding_info
    info.assign_attributes(attributes)
    save_audited!(info)

    render json: {
      participant_event_id: @participant_event.id,
      url: registration_url(@participant_event, page: :safeguarding),
      safeguarding: serialize_info(info)
    }
  end

  private

  def load_participant_event!
    @participant_event = ParticipantEvent.includes(:event, :participant).find(params[:participant_event_id])
    Current.event = @participant_event.event
  end

  def refuse_unusable_flags!(attributes)
    # The admin form leaves the checkbox out for these events.
    if attributes.key?(:freedom_waiver_granted) && !@participant_event.event.freedom_waivers_enabled?
      halt error: "#{@participant_event.event.name} doesn't use freedom waivers."
    end

    return if @participant_event.requires_guardian?

    # The model would switch these straight back on without saying so.
    refused = ADULT_DEFAULTS.select { |name| attributes[name] == false }
    halt error: "#{refused.to_sentence} can't be turned off for someone who doesn't need a guardian." if refused.any?
  end

  def serialize_info(info)
    without_typed_text(SafeguardingInfo, FIELDS.index_with { |field| info.public_send(field) }).merge(
      freedom_waivers_used: @participant_event.event.freedom_waivers_enabled?
    )
  end

  # As the API does: a role kept from contact details still gets a first name
  # and a number to call.
  def serialize_contact(contact)
    visible = SensitiveFields.visible(EmergencyContact,
      { name: contact.name, phone: contact.phone, email: contact.email, relationship: contact.relationship },
      pii: view_registration_pii?(@participant_event))
    {
      **visible,
      name: person_name(visible.fetch(:name) { contact.first_name }),
      priority: contact.priority,
      guardian_name: (contact.guardian&.full_name if visible.key?(:name))
    }
  end
end
