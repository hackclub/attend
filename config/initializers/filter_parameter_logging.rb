Rails.application.config.filter_parameters += [
  # Authentication & security
  :passw, :email, :secret, :token, :_key, :crypt, :salt, :certificate, :otp, :ssn,
  /\Acode\z/, # OAuth authorization codes (ConnectedAccountsController)
  /\Ainvite\z/, # the token in a participant's invitation link (OnboardingController)

  # Identity fields
  :name, :first_name, :last_name, :legal_first_name, :legal_last_name, :preferred_name,
  :given_name, :family_name, :pronouns,

  # Contact information
  :phone, :phone_number, :address, :slack_id,
  /\Acity\z/, :postal_code, :connection_detail,

  # Dates
  :date_of_birth, :birthdate,

  # Visa letters (the verification code also unlocks the letter download)
  :nationality, :place_of_birth, :verification_code, :custom_answers,

  # Health & medical
  :allergies, :medical_conditions, :medications, :emergency_action_plan,
  :intolerances, :life_threatening_allergies,
  :has_anaphylaxis_risk, :requires_refrigeration, :additional_notes,
  :diet_type, :cross_contamination_risk,
  :dietary_requirements, :health_response, :health_notes,

  # Accessibility & neurodivergence
  :mobility_needs, :sensory_needs, :communication_needs, :other_needs,
  :has_adhd, :has_dyslexia, :has_autism, :neurodivergent_notes,
  :uses_wheelchair, :step_free_required,
  :needs_captioning, :needs_large_print, :needs_sign_language,

  # Religious & cultural
  :religious_practices,

  # Emergency contact
  :authorized_pickup_adults, :other_instructions, :relationship,

  # Safeguarding
  :high_support_notes, :high_support_flag, :freedom_waiver_granted, :can_leave_unaccompanied,
  :summary, :details, :actions_taken, :body,
  :staff_response, :requester_note, :requested_changes,

  # ID documents (Api::V1::IdChecksController never accepts these; this is a backstop)
  :document_number, :mrz, /\Acan\z/, :photo,

  # External event files can have access tokens in their URLs.
  :external_url,

  # Legal
  :code_of_conduct_signature,

  # Slack interactivity (Api::V1::SlackInteractionsController): one JSON string
  # holding whatever was typed in Slack, incident report comments included,
  # and Slack's legacy verification token
  /\Apayload\z/,

  # Catch-all for notes fields
  /_notes\z/
]
