class MedicalToolbox < ApplicationToolbox
  include ToolInput
  include TypedText

  # Sensitive: medical, dietary, and accessibility records. Full clinical detail is
  # visible only to event_admin/safeguarding_lead; ops sees a limited view.

  tool "Show a participant's medical, dietary, and accessibility records. " \
       "Detail level follows your event role.", access: :read, scope: "medical:read" do
    param :participant_event_id, :string, "ParticipantEvent ID"
  end
  def show
    @participant_event = ParticipantEvent.find(params[:participant_event_id])
    Current.event = @participant_event.event
    authorize! @participant_event, :view_medical?

    full = full_details?

    render json: {
      participant_event_id: @participant_event.id,
      detail_level: full ? "full" : "limited",
      url: registration_url(@participant_event, page: :medical),
      medical: serialize_medical(@participant_event.medical, full: full),
      dietary: serialize_dietary(@participant_event.dietary),
      accessibility: serialize_accessibility(@participant_event.accessibility, full: full)
    }
  end

  MEDICAL_FIELDS = %i[allergies allergy_severity has_anaphylaxis_risk medical_conditions medications
    requires_refrigeration emergency_action_plan additional_notes].freeze
  DIETARY_FIELDS = %i[diet_type cross_contamination_risk intolerances life_threatening_allergies notes].freeze
  ACCESSIBILITY_FIELDS = %i[has_adhd has_dyslexia has_autism neurodivergent_notes uses_wheelchair step_free_required
    needs_captioning needs_large_print needs_sign_language other_needs mobility_needs sensory_needs communication_needs
    light_sensitivity noise_sensitivity strobe_sensitivity prayer_space_required requires_private_space
    religious_practices distance_limitations unavailable_times].freeze
  # Left out with MedicalPolicy::FULL_DETAIL_FIELDS for ops, whose read-only
  # medical page in the admin doesn't have them.
  FULL_DETAIL_ONLY = %i[distance_limitations unavailable_times].freeze

  tool "Update a participant's medical record, creating it if there is none. Event admins and safeguarding leads only. " \
       "Only what you pass changes; an empty string clears a text field.",
    access: :write, scope: "medical:write" do
    param :participant_event_id, :string, "ParticipantEvent ID"
    param :allergies, :string, "Allergies", optional: true
    param :allergy_severity, :string, "Allergy severity", optional: true
    param :has_anaphylaxis_risk, :boolean, "At risk of anaphylaxis", optional: true
    param :medical_conditions, :string, "Medical conditions", optional: true
    param :medications, :string, "Medications", optional: true
    param :requires_refrigeration, :boolean, "Has medication that must be kept cold", optional: true
    param :emergency_action_plan, :string, "Emergency action plan", optional: true
    param :additional_notes, :string, "Additional notes", optional: true
  end
  def update
    attributes = authorize_update!(Medical, MEDICAL_FIELDS)

    medical = @participant_event.medical || @participant_event.build_medical
    medical.assign_attributes(last_updated_by: current_user, **attributes)
    save_audited!(medical)
    render json: { medical: serialize_medical(medical, full: full_details?) }
  end

  tool "Update a participant's dietary requirements, creating the record if there is none. Event admins and " \
       "safeguarding leads only. Only what you pass changes; an empty string clears a text field or diet_type.",
    access: :write, scope: "medical:write" do
    param :participant_event_id, :string, "ParticipantEvent ID"
    param :diet_type, :string, "Diet", enum: Dietary.diet_types.keys, optional: true
    param :cross_contamination_risk, :boolean, "Traces in shared cooking are a risk", optional: true
    param :intolerances, :string, "Food intolerances", optional: true
    param :life_threatening_allergies, :string, "Life-threatening food allergies", optional: true
    param :notes, :string, "Dietary notes", optional: true
  end
  def update_dietary
    attributes = authorize_update!(Dietary, DIETARY_FIELDS)
    check_choice!(attributes, :diet_type, Dietary.diet_types.keys)

    dietary = @participant_event.dietary || @participant_event.build_dietary
    dietary.assign_attributes(attributes)
    save_audited!(dietary)
    render json: { dietary: serialize_dietary(dietary) }
  end

  tool "Update a participant's accessibility needs, creating the record if there is none. Event admins and " \
       "safeguarding leads only. Only what you pass changes; an empty string clears a text field.",
    access: :write, scope: "medical:write" do
    param :participant_event_id, :string, "ParticipantEvent ID"
    param :uses_wheelchair, :boolean, "Needs a wheelchair accessible room or venue", optional: true
    param :step_free_required, :boolean, "Needs step-free access", optional: true
    param :mobility_needs, :string, "Mobility needs", optional: true
    param :distance_limitations, :string, "How far they can walk", optional: true
    param :needs_captioning, :boolean, "Needs captioning or hearing assistance", optional: true
    param :needs_sign_language, :boolean, "Needs a sign language interpreter", optional: true
    param :needs_large_print, :boolean, "Needs large print", optional: true
    param :communication_needs, :string, "Communication needs", optional: true
    param :light_sensitivity, :boolean, "Sensitive to light", optional: true
    param :noise_sensitivity, :boolean, "Sensitive to noise", optional: true
    param :strobe_sensitivity, :boolean, "Sensitive to strobe lighting", optional: true
    param :sensory_needs, :string, "Sensory needs", optional: true
    param :has_adhd, :boolean, "Has ADHD", optional: true
    param :has_autism, :boolean, "Has autism", optional: true
    param :has_dyslexia, :boolean, "Has dyslexia", optional: true
    param :neurodivergent_notes, :string, "What helps with learning and cognitive needs", optional: true
    param :prayer_space_required, :boolean, "Needs a prayer space", optional: true
    param :requires_private_space, :boolean, "Needs a private space", optional: true
    param :religious_practices, :string, "Religious practices to plan around", optional: true
    param :unavailable_times, :string, "Times they aren't available", optional: true
    param :other_needs, :string, "Other needs", optional: true
  end
  def update_accessibility
    attributes = authorize_update!(Accessibility, ACCESSIBILITY_FIELDS)

    accessibility = @participant_event.accessibility || @participant_event.build_accessibility
    accessibility.assign_attributes(attributes)
    save_audited!(accessibility)
    render json: { accessibility: serialize_accessibility(accessibility, full: full_details?) }
  end

  private

  # Loads the registration, checks the user may edit its health records, and
  # returns the fields they passed.
  def authorize_update!(model, fields)
    @participant_event = ParticipantEvent.find(params[:participant_event_id])
    Current.event = @participant_event.event
    authorize! @participant_event, :update_medical?

    passed(*fields).tap do |attributes|
      require_changes!(attributes)
      check_booleans!(attributes, model)
    end
  end

  # The role decides, so it's the same answer whether or not there is a
  # medical record yet.
  def full_details?
    MedicalPolicy.new(current_user, @participant_event.medical || Medical.new(participant_event: @participant_event)).show_full_details?
  end

  def serialize_medical(m, full:)
    return nil if m.nil?

    base = { allergies: m.allergies, allergy_severity: m.allergy_severity,
             has_anaphylaxis_risk: m.has_anaphylaxis_risk, requires_refrigeration: m.requires_refrigeration }
    return base unless full

    without_typed_text(Medical, base.merge(medical_conditions: m.medical_conditions, medications: m.medications,
      emergency_action_plan: m.emergency_action_plan, additional_notes: m.additional_notes,
      last_updated_by: m.last_updated_by&.display_name_or_fallback))
  end

  def serialize_dietary(d)
    return nil if d.nil?

    without_typed_text(Dietary, { diet_type: d.diet_type, life_threatening_allergies: d.life_threatening_allergies,
      intolerances: d.intolerances, cross_contamination_risk: d.cross_contamination_risk, notes: d.notes })
  end

  def serialize_accessibility(a, full:)
    return nil if a.nil?

    hidden = full ? [] : MedicalPolicy::FULL_DETAIL_FIELDS.fetch("Accessibility").map(&:to_sym) + FULL_DETAIL_ONLY
    without_typed_text(Accessibility, (ACCESSIBILITY_FIELDS - hidden).index_with { |field| a.public_send(field) })
  end
end
