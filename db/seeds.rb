puts "Seeding database..."

event = Event.find_or_create_by!(slug: "midnight-vienna-2026") do |e|
  e.name = "Midnight, Vienna 2026"
  e.support_email = "midnight@hackclub.com"
  e.starts_at = DateTime.new(2026, 6, 15, 18, 0, 0)
  e.ends_at = DateTime.new(2026, 6, 18, 12, 0, 0)
  e.location_city = "Vienna"
  e.location_country = "Austria"
  e.timezone = "America/Los_Angeles"
  e.registration_open_at = DateTime.new(2025, 12, 1, 0, 0, 0)
  e.registration_close_at = DateTime.new(2026, 5, 15, 23, 59, 59)
  e.config = {
    "contact_email" => "midnight@hackclub.com",
    "required_onboarding_steps" => %w[profile travel accommodation health guardian],
    "required_guardian_steps" => %w[details emergency permissions consents],
    "required_consent_types" => %w[event_consent medical_release code_of_conduct media waiver]
  }
end
puts "Created event: #{event.name}"

if Rails.env.development?
  admin = User.find_or_create_by!(email: "admin@hackclub.com") do |u|
    u.name = "Admin User"
    u.global_role = "global_admin"
  end
  puts "Created admin user: #{admin.email}"

  event_admin = User.find_or_create_by!(email: "eventadmin@hackclub.com") do |u|
    u.name = "Event Admin"
    u.global_role = "no_role"
  end
  EventRoleAssignment.find_or_create_by!(user: event_admin, event: event, role: "event_admin")
  puts "Created event admin: #{event_admin.email}"

  ops_staff = User.find_or_create_by!(email: "ops@hackclub.com") do |u|
    u.name = "Ops Staff"
    u.global_role = "no_role"
  end
  EventRoleAssignment.find_or_create_by!(user: ops_staff, event: event, role: "ops")
  puts "Created ops staff: #{ops_staff.email}"

  limited_staff = User.find_or_create_by!(email: "limited@hackclub.com") do |u|
    u.name = "Limited Staff"
    u.global_role = "no_role"
  end
  EventRoleAssignment.find_or_create_by!(user: limited_staff, event: event, role: "limited")
  puts "Created limited staff: #{limited_staff.email}"

  safeguarding = User.find_or_create_by!(email: "safeguarding@hackclub.com") do |u|
    u.name = "Safeguarding Lead"
    u.global_role = "no_role"
  end
  EventRoleAssignment.find_or_create_by!(user: safeguarding, event: event, role: "safeguarding_lead")
  puts "Created safeguarding lead: #{safeguarding.email}"

  participant_user = User.find_or_create_by!(email: "participant@example.com") do |u|
    u.name = "Test Participant"
    u.global_role = "no_role"
    # Nobody signs in with Hack Club Auth in dev, and events need this to submit.
    u.oidc_claims = { "verification_status" => "verified" }
  end

  participant = Participant.find_or_create_by!(email: "participant@example.com") do |p|
    p.user = participant_user
    p.legal_first_name = "Test"
    p.legal_last_name = "Participant"
    p.preferred_name = "Testy"
    p.date_of_birth = Date.new(2008, 5, 15)
    p.phone = "+12025551234"
    p.pronouns = "they/them"
    p.country_of_residence = "United States"
    p.city = "San Francisco"
  end
  puts "Created participant: #{participant.full_name}"

  pe = ParticipantEvent.find_or_create_by!(participant: participant, event: event) do |pe|
    pe.status = "in_progress"
    pe.onboarding_step = 1
  end
  puts "Created participant event registration"

  guardian = Guardian.find_or_create_by!(email: "guardian@example.com") do |g|
    g.legal_first_name = "Parent"
    g.legal_last_name = "Guardian"
    g.phone = "+12025559876"
    g.relationship_default = "Parent"
    g.country = "United States"
    g.time_zone = "America/Los_Angeles"
  end
  puts "Created guardian: #{guardian.full_name}"

  gpe = GuardianParticipantEvent.find_or_create_by!(
    guardian: guardian,
    participant_event: pe
  ) do |gpe|
    gpe.relationship = "Parent"
    gpe.is_primary_guardian = true
    gpe.status = "pending"
  end
  puts "Created guardian-participant link"

  Medical.find_or_create_by!(participant_event: pe) do |m|
    m.allergies = "Peanuts"
    m.has_anaphylaxis_risk = true
    m.medical_conditions = "Mild asthma"
  end

  Dietary.find_or_create_by!(participant_event: pe) do |d|
    d.diet_type = "vegetarian"
    d.cross_contamination_risk = true
    d.life_threatening_allergies = "Peanuts - severe allergy"
  end

  Accessibility.find_or_create_by!(participant_event: pe) do |a|
    a.noise_sensitivity = true
    a.sensory_needs = "May need quiet breaks during loud events"
  end
  puts "Created medical, dietary, and accessibility records"

  # Haven: a series with registration branding and one local city event, so
  # a branded registration can be walked through as an adult and as a minor.
  haven = EventSeries.find_or_create_by!(slug: "haven") do |s|
    s.name = "Haven"
    s.contact_email = "haven@hackclub.com"
  end
  haven.update!(
    brand: {
      "background" => "#fff6d6", "ink" => "#4a2a12", "accent" => "#ed5615", "accent_fill" => "#b8430f",
      "secondary" => "#b8c220", "highlight" => "#fba71f", "card_from" => "#ffe382", "card_to" => "#fee0b1",
      "body_font" => "jua", "heading_font" => "darumadrop-one", "nav_style" => "progress",
      "logo_image" => "brands/haven/haven-logo-color.webp",
      "mascot_image" => "brands/haven/hedgehog.webp",
      "footer_image" => "brands/haven/bottom-bushes.webp",
      "tokens" => {
        "bg-elev-2" => "#fffaea", "bg-elev-3" => "#fff3cf", "bg-sunken" => "#f6e3ad",
        "text" => "#5b3a1e", "text-soft" => "#6e4a2a", "text-muted" => "#8a6440", "text-faint" => "#a88660",
        "border-soft" => "#fbefcc", "border" => "#f0dca6", "border-strong" => "#a67b45", "border-card" => "#ecd29a",
        "accent-fill-hover" => "#9a370b", "success-strong" => "#97a01a", "success-text" => "#5f6610", "done-fill" => "#6b7212"
      }
    },
    registration_note: "Bring a laptop! You'll need one to build your project at the event.",
    address_note: "We ask for your address for safety reasons, and so we can ship prizes to attendees in the US.",
    tshirt_note: "Unisex, US sizing. You'll pick it up at the event.",
    hide_privacy_notes: true
  )

  haven_boston = Event.find_or_create_by!(slug: "haven-boston") do |e|
    e.name = "Haven Boston"
    e.event_series = haven
    e.starts_at = DateTime.new(2026, 11, 14, 9, 0, 0)
    e.ends_at = DateTime.new(2026, 11, 15, 17, 0, 0)
    e.venue_name = "Boston Public Library"
    e.location_city = "Boston"
    e.location_country = "United States"
    e.support_email = "haven@hackclub.com"
    e.timezone = "America/New_York"
    e.travel_enabled = false
    e.accommodation_enabled = false
  end
  puts "Created Haven series and event: #{haven_boston.name}"

  ParticipantEvent.find_or_create_by!(participant: participant, event: haven_boston) do |registration|
    registration.status = "in_progress"
    registration.onboarding_step = 0
  end

  minor_user = User.find_or_create_by!(email: "minor@example.com") do |u|
    u.name = "Minor Participant"
    u.global_role = "no_role"
    # Nobody signs in with Hack Club Auth in dev, and events need this to submit.
    u.oidc_claims = { "verification_status" => "verified" }
  end
  minor = Participant.find_or_create_by!(email: "minor@example.com") do |p|
    p.user = minor_user
    p.legal_first_name = "Mina"
    p.legal_last_name = "Participant"
    p.date_of_birth = Date.new(2011, 3, 2)
    p.phone = "+12025551235"
    p.country_of_residence = "United States"
    p.city = "Boston"
  end
  ParticipantEvent.find_or_create_by!(participant: minor, event: haven_boston) do |registration|
    registration.status = "in_progress"
    registration.onboarding_step = 0
  end
  puts "Created Haven registrations for #{participant.email} and #{minor.email}"
end

# Staff training: the two badges, and a draft course with placeholder
# content to build the real one from. Requirements are set per badge in
# /admin/training.
event_badge = TrainingBadge.find_or_create_by!(slug: "hack-club-child-safety-event") do |badge|
  badge.name = "Hack Club Child Safety Event"
  badge.description = "Completed Hack Club's child safety training for working at events."
  badge.validity_months = 12
  badge.required_roles = %w[event_admin ops limited safeguarding_lead volunteer]
end
TrainingBadge.find_or_create_by!(slug: "safeguarding-child-safety-trained") do |badge|
  badge.name = "Safeguarding/Child Safety Trained"
  badge.description = "Completed Hack Club's in-depth safeguarding training."
  badge.validity_months = 24
  badge.required_roles = %w[safeguarding_lead]
end
unless TrainingCourse.exists?(slug: "example-child-safety")
  course = TrainingCourse.create!(title: "Example child safety course", slug: "example-child-safety", badge: event_badge,
    summary: "Placeholder content for trying the course flow in development.", estimated_minutes: 10)
  course.lessons.create!(title: "Why this matters", body: "## Placeholder\n\nReplace this with the real lesson.\n\n> Callouts look like this.")
  quiz = course.lessons.create!(title: "Check your understanding", body: "A short quiz.", require_full_watch: true)
  question = quiz.questions.new(prompt: "Placeholder: who should you tell about a concern?", explanation: "Placeholder explanation.")
  question.options.build(body: "The safeguarding lead", correct: true, explanation: "Placeholder: why this is right.")
  question.options.build(body: "Nobody", explanation: "Placeholder: why this is wrong.")
  question.save!
end
puts "Created training badges and an example draft course"

puts "Seeding complete!"
