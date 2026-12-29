class ParticipantEvent < ApplicationRecord
  include WalletPassUpdatable
  include TravelCalendarCacheInvalidatable

  self.implicit_order_column = "created_at"

  has_paper_trail

  belongs_to :participant
  belongs_to :event
  belongs_to :nfc_badge_assigned_by, class_name: "User", optional: true
  belongs_to :um_verified_by, class_name: "User", optional: true

  # Proof that the airline UM (unaccompanied minor) service was actually booked —
  # e.g. a booking confirmation showing the UM service.
  has_one_attached :um_proof
  UM_PROOF_CONTENT_TYPES = %w[image/jpeg image/png image/webp image/heic image/heif application/pdf].freeze
  UM_PROOF_MAX_BYTES = 25.megabytes

  has_many :guardian_participant_events, dependent: :destroy
  has_many :guardians, through: :guardian_participant_events

  has_one :travel_inbound, -> { where(direction: "inbound") }, class_name: "Travel"
  has_one :travel_outbound, -> { where(direction: "outbound") }, class_name: "Travel"
  has_many :travels, dependent: :destroy

  has_one :accommodation, dependent: :destroy
  has_one :medical, dependent: :destroy
  has_many :room_assignments, dependent: :destroy
  has_many :rooming_roster_entries, dependent: :destroy
  # The main-stay room. Pre/post-event stays live in room_assignments,
  # one per rooming context.
  has_one :room_assignment, -> { main_stay }
  has_one :room, through: :room_assignment
  has_many :roommate_preferences, dependent: :destroy
  has_many :roommate_exclusions, dependent: :destroy
  # The other side of the pairing — someone else naming this participant as a
  # preferred or excluded roommate also holds a foreign key to us.
  has_many :inbound_roommate_preferences, class_name: "RoommatePreference", foreign_key: :preferred_participant_event_id, dependent: :destroy, inverse_of: :preferred_participant_event
  has_many :inbound_roommate_exclusions, class_name: "RoommateExclusion", foreign_key: :excluded_participant_event_id, dependent: :destroy, inverse_of: :excluded_participant_event
  has_one :dietary, dependent: :destroy
  has_one :accessibility, dependent: :destroy
  has_one :safeguarding_info, dependent: :destroy

  has_many :emergency_contacts, dependent: :destroy
  accepts_nested_attributes_for :emergency_contacts, allow_destroy: true, reject_if: :all_blank

  has_many :consents, dependent: :destroy
  # Incidents and notes outlive the participant's enrolment — they stay on the
  # event as a safeguarding record — but the join rows pointing at us can't.
  has_many :incidents, dependent: :nullify
  has_many :notes, dependent: :nullify
  has_many :incident_participants, dependent: :destroy
  has_many :scans, dependent: :destroy
  has_many :slack_blast_recipients, dependent: :destroy
  has_many :message_deliveries, dependent: :destroy
  has_many :registration_change_requests, dependent: :destroy
  has_many :registration_transitions, class_name: "Registration::Transition", dependent: :delete_all
  has_many :group_memberships, dependent: :destroy
  has_many :groups, through: :group_memberships
  # The latest scan that placed this participant somewhere, for their status.
  # DISTINCT ON keeps it to one row per registration, so lists preload it in
  # a single query. Preload it, never includes: eager loading drops the order.
  has_one :latest_placing_scan, -> {
    placing.select("DISTINCT ON (scans.participant_event_id) scans.*")
      .order("scans.participant_event_id", scanned_at: :desc, created_at: :desc)
  }, class_name: "Scan"

  enum :status, {
    invited: "invited",
    in_progress: "in_progress",
    awaiting_guardian: "awaiting_guardian",
    complete: "complete",
    withdrawn: "withdrawn",
    rejected: "rejected"
  }

  # Verification of a self-declared airline UM booking. Many participants
  # confuse "under 18 travelling alone" with the airline's paid UM service, so
  # UM is only surfaced to staff once an admin has approved the proof.
  enum :um_status, {
    none: "none",
    pending: "pending",
    approved: "approved",
    rejected: "rejected"
  }, prefix: :um

  validates :participant_id, presence: true
  validates :event_id, presence: true
  validates :participant_id, uniqueness: { scope: :event_id }
  # An integration's invitation records whatever birthday it was sent, even
  # one that ages the participant out: signup forms see typos, and the signup
  # shouldn't be lost over one. Onboarding then holds them at the profile step
  # until staff correct it (see #too_old_for_event?).
  attr_accessor :skip_age_check
  validate :participant_not_too_old, on: :create, unless: :skip_age_check
  validate :participant_not_banned, on: :create
  # Only a new upload, so a registration with an older file can still be saved.
  validate :um_proof_is_image_or_pdf, if: -> { attachment_changes["um_proof"].present? }

  # Hooked on the status column rather than mark_complete_if_eligible!, so
  # every route to complete (DocuSeal, guardian portal, admin status edits,
  # CSV import) invites without each one remembering to. A participant change
  # is a duplicate merge handing a complete registration to the Slack-linked row.
  after_commit :invite_to_slack_channel, on: %i[create update],
    if: -> { (saved_change_to_status? || saved_change_to_participant_id?) && complete? }

  # Hooked on the column rather than #transition_to!, so a status change that
  # didn't come through it still lands in the history, marked untracked.
  after_create :record_initial_transition
  after_update :record_status_transition, if: :saved_change_to_status?

  # Statuses that mean the participant has opened the wizard themselves, so
  # whatever invitation they were sent has done its job.
  STARTED_STATUSES = %w[in_progress awaiting_guardian complete].freeze

  # An invitation only gets stamped accepted when its own link is clicked, so
  # someone who signs in and starts from their dashboard instead leaves it
  # "pending" forever: staff see them on the pending invitations tab, the
  # series chase counts them, and the invite form will happily mint them
  # another one. Hooked on status, like the Slack invite, so every route into
  # the wizard (link, dashboard, admin status edit) closes it.
  after_commit :accept_invitations, on: %i[create update],
    if: -> { saved_change_to_status? && STARTED_STATUSES.include?(status) }

  # Registrations still on the books. Withdrawn and rejected rows stay for the
  # audit trail, but dashboard totals, headcounts and "who still needs X"
  # arithmetic must leave them out.
  INACTIVE_STATUSES = %w[withdrawn rejected].freeze
  scope :active, -> { where.not(status: INACTIVE_STATUSES) }

  def inactive?
    INACTIVE_STATUSES.include?(status)
  end

  # Registrations on a participant nobody has signed in as, under this address:
  # what inviting or importing it leaves behind until the person opens
  # onboarding (see Participant#take_over_registration!).
  scope :unclaimed_with_email, ->(email) {
    where(participant_id: Participant.where(user_id: nil).where("LOWER(email) = ?", email.to_s.downcase).select(:id))
  }

  # Whether the person has been in the wizard for this one, going by what only
  # they can leave behind. The status doesn't say: staff reinstating an invited
  # person makes it in_progress.
  def opened_by_participant?
    onboarding_step.to_i.positive? || onboarding_intro_seen_at.present? || code_of_conduct_accepted_at.present? ||
      awaiting_guardian? || complete?
  end

  # Whether the person has at least opened onboarding, even if they left nothing
  # behind. An invited registration, imported ones included, only gets past that
  # by them opening it or by staff reinstating it, so an in-progress one counts
  # unless reinstating is all that made it so. The history doesn't go back to
  # the oldest registrations; those get the benefit of the doubt.
  def started_by_participant?
    return true if opened_by_participant?
    return false unless in_progress?

    into_progress = registration_transitions.select { |transition| transition.to_status == "in_progress" }
    into_progress.empty? || !into_progress.all?(&:caused_by_reinstated?)
  end

  # Onto an unclaimed participant holding only the email and legal name, which
  # the event's staff already have. For registrations the person hasn't opened.
  def move_to_own_participant!
    own = Participant.new(participant.slice(:email, :legal_first_name, :legal_last_name))
    own.save!(validate: false)
    previous = participant
    update!(participant: own)
    previous.carry_sibling_groups_to(own, event)
  end

  # Rejecting someone, or undoing it, is an event-admin decision (see
  # ParticipantEventPolicy#unreject?). The general update? bar lets ops,
  # limited and even the participant themselves through, so every path that
  # writes status must check the stricter policy and then opt in here.
  # Anything that forgets fails validation instead of silently flipping it.
  attr_accessor :rejection_change_authorized
  validate :rejection_change_must_be_authorized, on: :update

  def um_proof_is_image_or_pdf
    errors.add(:um_proof, "must be an image or a PDF") unless um_proof.content_type.in?(UM_PROOF_CONTENT_TYPES)
    errors.add(:um_proof, "must be less than 25MB") if um_proof.blob.byte_size > UM_PROOF_MAX_BYTES
  end
  private :um_proof_is_image_or_pdf

  # The one place the status column is written. Every change is recorded as
  # a Registration::Transition with its cause and whoever made it.
  #
  # rejection_authorized: the caller checked ParticipantEventPolicy#change_status?
  # (see above). Returns false, writing nothing, when it's already there.
  #
  # requirements: the Registration::Requirements this change was derived
  # from, when the caller has one, so the record of what the registration is
  # now stuck on doesn't derive them all over again.
  def transition_to!(new_status, cause:, actor: Current.user, rejection_authorized: false, metadata: {}, requirements: nil)
    return false if status == new_status.to_s

    @pending_transition = { cause: cause, actor: actor, metadata: metadata, requirements: requirements }
    self.rejection_change_authorized = rejection_authorized
    update!(status: new_status)
    true
  ensure
    @pending_transition = nil
    self.rejection_change_authorized = nil
  end

  # The statuses staff may set by hand. Everything else follows what the
  # registration still needs, so there is nothing to set: fix the missing
  # requirement and the status moves by itself.
  STAFF_SETTABLE_STATUSES = %w[withdrawn rejected in_progress].freeze

  # Withdraw or reject, or with in_progress undo either. The caller checks
  # ParticipantEventPolicy#change_status? first.
  def set_by_staff!(new_status, actor: Current.user, metadata: {})
    new_status = new_status.to_s
    raise ArgumentError, "#{new_status} can't be set by hand" unless STAFF_SETTABLE_STATUSES.include?(new_status)

    if new_status == "in_progress"
      reinstate!(actor: actor, metadata: metadata)
    else
      transition_to!(new_status, cause: new_status, actor: actor, rejection_authorized: true, metadata: metadata)
    end
  end

  # Back from withdrawn or rejected to wherever its requirements put it.
  # For a registration that's neither, this is just a sync.
  def reinstate!(actor: Current.user, metadata: {})
    transition_to!(:in_progress, cause: :reinstated, actor: actor, rejection_authorized: true, metadata: metadata) if inactive?
    sync_status!(cause: :reinstated, actor: actor)
  end

  # Brings the status in line with what the registration still needs (see
  # Registration::Requirements#stage). Called whenever something a
  # requirement reads has changed; safe to call at any time.
  #
  # Returns true when the status changed. notify: false keeps it quiet, for
  # backfills.
  def sync_status!(cause:, actor: Current.user, notify: true)
    return false if new_record? || destroyed?

    # Concurrent webhooks (or a webhook racing a guardian's commit hook) can
    # both get here. Deriving under a row lock means only one of them makes
    # the change and sends the email.
    previous = nil
    # Derived once, under the lock, and reused for everything this sync
    # goes on to ask: where the status lands, what it is stuck on, and
    # whether submitting is all that's left.
    requirements = nil
    changed = with_lock do
      reset_document_memoisation!
      requirements = Registration::Requirements.new(self)
      target = requirements.stage

      moved = target != status
      if moved
        previous = status
        self.onboarding_completed_at ||= Time.current if target == "complete"
        transition_to!(target, cause: cause, actor: actor, requirements: requirements)
      end
      note_signature_outstanding(requirements) unless complete?
      moved
    end

    if notify
      if changed && complete?
        ParticipantMailer.registration_confirmed(participant_event: self).deliver_later unless reopened_for_data_only?
      elsif !complete?
        # Sent here rather than by ReopenParticipantsForCustomDocumentsJob:
        # whichever sync gets to a registration first is the one that reopens
        # it, and the job would find it already reopened and tell nobody.
        if changed && previous == "complete"
          ParticipantMailer.new_document_ready(participant_event: self).deliver_later if new_document_to_sign?
          # The event switched something on, or moved its dates, and they
          # now owe an answer they were never asked for.
          if cause.to_s == "settings_changed"
            ParticipantMailer.information_needed(participant_event: self).deliver_later
          end
        end
        remind_to_submit_if_only_step_left(requirements)
      end
    end

    changed
  end

  # A document that applies to them and was never issued to them: one the
  # event added after they finished. A document they opted into, or whose
  # signature staff discarded, has a consent on file and they already know
  # about it. Nobody can sign while guardian invites are locked, so there is
  # nothing to tell them until those unlock.
  def new_document_to_sign?
    return false if event.guardian_invites_locked?

    pending_custom_documents.any? { |document| custom_document_consent(document).nil? }
  end

  # SQL mirror of !onboarding_complete? so list filters don't have to load
  # every row into Ruby. Keep in sync with #onboarding_complete?.
  scope :missing_onboarding_data, ->(accommodation_required:, travel_required: true) {
    clauses = [
      "NOT EXISTS (SELECT 1 FROM medicals m WHERE m.participant_event_id = participant_events.id)",
      "NOT EXISTS (SELECT 1 FROM dietaries d WHERE d.participant_event_id = participant_events.id)",
      "NOT EXISTS (SELECT 1 FROM accessibilities a WHERE a.participant_event_id = participant_events.id)",
      "NOT EXISTS (SELECT 1 FROM safeguarding_infos si WHERE si.participant_event_id = participant_events.id)",
      "NOT EXISTS (SELECT 1 FROM consents c WHERE c.participant_event_id = participant_events.id)"
    ]
    if travel_required
      clauses << "NOT EXISTS (SELECT 1 FROM travels t WHERE t.participant_event_id = participant_events.id AND t.direction = 'inbound')"
      clauses << "NOT EXISTS (SELECT 1 FROM travels t WHERE t.participant_event_id = participant_events.id AND t.direction = 'outbound')"
    end
    if accommodation_required
      clauses << "NOT EXISTS (SELECT 1 FROM accommodations ac WHERE ac.participant_event_id = participant_events.id)"
    end
    where(clauses.join(" OR "))
  }



  def primary_guardian
    if guardian_participant_events.loaded?
      guardian_participant_events.find(&:is_primary_guardian)
    else
      guardian_participant_events.find_by(is_primary_guardian: true)
    end
  end

  # Their visa letter application for this event, if they made one: the one
  # on their Hack Club account, otherwise one under their email, unless it's
  # someone else's account. VisaLetterApplication#registration is the same
  # match the other way.
  def visa_letter_application
    applications = event.visa_letter_applications
    email = participant.email.to_s.strip.downcase
    user_id = participant.user_id
    return applications.find_by(email: email) if user_id.nil?

    applications.find_by(user_id: user_id) || applications.where(user_id: [ nil, user_id ]).find_by(email: email)
  end

  def onboarding_complete?
    (travel_inbound.present? || !event.travel_enabled?) &&
      (travel_outbound.present? || !event.travel_enabled?) &&
      (accommodation.present? || !event.accommodation_enabled?) &&
      medical.present? &&
      dietary.present? &&
      accessibility.present? &&
      safeguarding_info.present? &&
      consents.any?
  end

  def travel_ready?
    return true unless event.travel_enabled?

    travel_inbound&.confirmed? && travel_outbound&.confirmed?
  end

  def travel_outstanding?
    !travel_ready?
  end

  # Resending the onboarding invitation only helps while the participant still
  # owes us their own information. Once they've submitted, what's outstanding
  # is the guardian's part, chased by resending the guardian invite instead.
  def invitation_resendable?
    invited? || in_progress?
  end

  # Removing someone from an event has to take their invitation with it. An
  # Invitation is keyed by email, not by registration, so one left behind is a
  # live key: OnboardingController re-creates the registration from it on the
  # next visit, and its `accepted_at IS NOT NULL` branch ignores expiry, so an
  # invitation anyone has ever clicked never stops working.
  #
  # Deliberately not a destroy callback. ParticipantMergeService and an event
  # teardown both destroy registrations without meaning "uninvite this person"
  # — in the merge case the registration is replaced, not withdrawn — so this
  # is called from the two places that do mean it.
  def revoke_invitations!
    event.invitations.for_email(participant.email).destroy_all
  end

  # An imported participant sits at `invited` until they open the wizard.
  # While the event is holding onboarding invitations and theirs hasn't gone
  # out, they haven't been told about the event, so the wizard stays shut even
  # if they find the event on their dashboard. A staff member sending their
  # invitation individually opens it for them.
  #
  # This is the one definition of "held" for a registration: the series
  # dashboard's `invitation` stage and the participant list's
  # `blocked_on=invitation` filter both read it, so nobody is chased to sign in
  # to a wizard that would turn them away. Pass `sent_emails` (from
  # Invitation.sent_emails_by_event) to check a list without a query per row;
  # .onboarding_held_in is the SQL form, kept next to this so the two move
  # together.
  def onboarding_held?(sent_emails: nil)
    return false unless invited?
    return false unless event.onboarding_invites_held?

    if sent_emails
      !sent_emails.include?(participant.email.to_s.downcase)
    else
      !event.invitations.sent.for_email(participant.email).exists?
    end
  end

  # The registrations at `event` for which #onboarding_held? is true, in SQL.
  def self.onboarding_held_in(event)
    return none unless event.onboarding_invites_held?

    emailed = Participant.where("LOWER(participants.email) IN (?)",
                                event.invitations.sent.select("LOWER(invitations.email)")).select(:id)
    where(event: event, status: :invited).where.not(participant_id: emailed)
  end

  def awaiting_guardian_completion?
    onboarding_complete? && guardian_participant_events.any? { |gpe| !gpe.complete? }
  end

  def requires_guardian?
    return true unless participant.date_of_birth.present?

    participant.minor_on?(event.local_start_date || Date.current)
  end

  # Whether a guardian has to wait for the participant to verify their identity
  # (Event#identity_verification_required?). Until then they aren't emailed and
  # can't open their portal. Can ask Hack Club Auth, but only about someone who
  # hasn't submitted and isn't already known to be verified.
  def guardian_waiting_for_identity_verification?
    [ nil, "verified" ].exclude?(RegistrationForm::Steps.new(self).identity_verification_status)
  end

  # A waiver was reset, so guardians who'd finished the portal have something
  # to sign again. Defaults to every guardian; pass a subset to reopen only
  # the ones the reset waiver belongs to.
  def reopen_guardian_portal_access!(guardian_participant_events = self.guardian_participant_events)
    guardian_participant_events.each do |gpe|
      gpe.update!(status: :in_progress) if gpe.completed?
    end
  end

  def guardian_replacement_eligible?
    requires_guardian? && guardian_participant_events.exists?
  end

  def age_on_event
    participant.age_on(event.local_start_date || Date.current)
  end

  def is_18_on_event?
    age_on_event == 18
  end

  # 19 or older by the last day of the event. Nobody that old may attend, so
  # onboarding won't let them past their profile, and they can't change the
  # birthday themselves: only staff can, through a change request.
  def too_old_for_event?
    return false unless participant&.date_of_birth.present? && event&.ends_at.present?

    age_at_event_end = participant.age_on(event.local_end_date)
    age_at_event_end.present? && age_at_event_end >= 19
  end

  # Still filling the wizard in for the first time. Adding an optional
  # document reopens a completed participant, so in_progress on its own
  # doesn't mean this.
  def in_onboarding?
    return true if invited?
    return false if complete? || inactive? || onboarding_completed_at.present?

    # A minor who has submitted is waiting on their guardian's side, or on
    # their own countersignature, not on the wizard.
    !(code_of_conduct_accepted_at.present? && requires_guardian?)
  end

  def assigned_to_room?
    room_assignments.any?
  end

  # Every room this person has, one per stay, in stay order. Reads the loaded
  # association when it's preloaded (room_assignments: { room: :rooming_context }).
  def rooms_by_stay
    room_assignments.map(&:room).sort_by { |room| room.rooming_context.sort_key }
  end

  # "101", or with rooms in other stays "101, 204 (Night after)". A room in
  # the stay during the event stays unlabelled, so events with only that
  # stay read exactly as they did before stays existed.
  def room_summary
    rooms_by_stay.map do |room|
      room.rooming_context.main? ? room.display_name : "#{room.display_name} (#{room.rooming_context.name})"
    end.join(", ").presence
  end

  def waiver_signed?
    signed_consent_of_type?("waiver")
  end

  # Waiver-type consents are unique per participant event (DB index), but
  # find_or_create_by! isn't atomic — concurrent portal/onboarding requests can
  # both miss the find. The loser of the insert race picks up the winner's row.
  def find_or_create_consent!(consent_type, &block)
    Consent.transaction(requires_new: true) do
      consents.find_or_create_by!(consent_type: consent_type, &block)
    end
  rescue ActiveRecord::RecordNotUnique
    consents.find_by!(consent_type: consent_type)
  end

  def freedom_waiver_signed?
    signed_consent_of_type?("freedom_waiver")
  end

  # Uses the already-loaded consents when eager-loaded, like the predicates
  # above.
  def consent_of_type(type)
    if consents.loaded?
      consents.find { |c| c.consent_type == type }
    else
      consents.find_by(consent_type: type)
    end
  end

  def applicable_custom_documents
    @applicable_custom_documents ||= event.active_custom_documents.select { |doc| doc.applies_to?(self) }
  end

  # Every optional document on offer to this participant, added or not.
  # Relevance still applies, so an adult is never offered an under-18s-only
  # document.
  def relevant_optional_custom_documents
    event.active_custom_documents.select { |doc| doc.optional? && doc.relevant_to?(self) }
  end

  # The "Add and sign" list — on offer but not taken up.
  def available_optional_custom_documents
    relevant_optional_custom_documents.reject { |doc| opted_into_custom_document?(doc) }
  end

  # Whether the participant has taken this optional document up. Once they
  # have, it behaves exactly like any other document: signable, visible to
  # their guardian, and blocking until signed.
  def opted_into_custom_document?(custom_document)
    consent = custom_document_consent(custom_document)
    consent.present? && !consent.withdrawn?
  end

  # Where this participant stands on one optional document, for the admin
  # table's column, filter, sort and grouping. Reads the consent row that
  # records the opt-in, so it costs no extra query when consents are
  # eager-loaded. Keep in sync with Admin::ParticipantsController's SQL
  # equivalents, which have to answer the same question in the database.
  def optional_document_state(custom_document)
    consent = custom_document_consent(custom_document)
    return :not_added if consent.nil?
    return :withdrawn if consent.withdrawn?

    consent.signed? ? :signed : :awaiting
  end

  def custom_document_consent(custom_document)
    if consents.loaded?
      consents.find { |c| c.custom_document_id == custom_document.id }
    else
      consents.find_by(custom_document_id: custom_document.id)
    end
  end

  # Adding or withdrawing a document mid-request invalidates everything
  # derived from the consent set, none of which #reload touches.
  def reset_document_memoisation!
    @applicable_custom_documents = nil
    @registration_requirements = nil
    self
  end

  def pending_custom_documents
    applicable_custom_documents.reject { |doc| custom_document_signed?(doc) }
  end

  def custom_documents_signed?
    pending_custom_documents.empty?
  end

  def custom_document_signed?(custom_document)
    if consents.loaded?
      consents.any? { |c| c.custom_document_id == custom_document.id && c.status == "signed" }
    else
      consents.where(custom_document_id: custom_document.id, status: "signed").exists?
    end
  end

  # Single source of truth for registration completion, shared by the DocuSeal
  # webhook and the guardian portal so neither path can complete a participant
  # the other would still consider blocked.
  #
  # ignoring_submission: answers "would this complete if the participant hit
  # submit?", which #remind_to_submit_if_only_step_left uses.
  def eligible_for_completion?(ignoring_submission: false)
    # Built fresh rather than read from #registration_requirements: this is
    # asked right after signatures and guardian rows change, and must not
    # answer from a list memoised earlier in the request.
    Registration::Requirements.new(self).completable?(ignoring_submission: ignoring_submission)
  end

  # Whether they hold a ticket: complete by what the registration needs
  # right now, not by the stored status. The two agree whenever every sync
  # has run. This is for the rows where one hasn't: statuses stored before
  # they were derived (until `rake registration:sync` has run), and any path
  # that misses its sync. A stale "complete" must not get a scannable QR
  # from the ticket API, and someone who has everything shouldn't be sent
  # back to onboarding by it. Answers changing once the event has started
  # still don't take a ticket away, and ended events stay as stored
  # (Requirements#stage).
  #
  # Derived fresh for the same reason as #eligible_for_completion?.
  def confirmed?
    Registration::Requirements.new(self).stage == "complete"
  end

  # Syncs, and says whether that completed the registration just now.
  #
  # cause: what just happened that might have been the last piece, for the
  # transition record.
  def mark_complete_if_eligible!(cause: :requirements_met)
    sync_status!(cause: cause) && complete?
  end

  SUBMISSION_REMINDER_DELAY = 15.minutes

  # Everything else can finish before the participant submits: they sign on
  # the documents step, and a guardian can reach the portal early (a staff
  # resend, the portal center) and do their whole part. Submitting, the review
  # step where they agree to the code of conduct, is then the only thing left,
  # and nothing else would ever prompt them, so the registration sat
  # in_progress with every signature in. Every change comes through
  # #sync_status!, so that is where we notice and email them, once.
  #
  # requirements: the ones #sync_status! just derived. Anything else asks
  # afresh.
  def remind_to_submit_if_only_step_left(requirements = nil)
    return false if code_of_conduct_accepted_at.present?

    requirements ||= Registration::Requirements.new(self)
    return false unless requirements.completable?(ignoring_submission: true)

    claimed = self.class.where(id: id, submission_reminder_sent_at: nil)
      .update_all(submission_reminder_sent_at: Time.current, updated_at: Time.current)
    return false unless claimed == 1

    # Someone signing on the documents step usually clicks straight through to
    # submit; give them time, and the mailer skips anyone who did.
    ParticipantMailer.submission_needed(participant_event: self).deliver_later(wait: SUBMISSION_REMINDER_DELAY)
    true
  end

  # The status in the words staff and participants see. The status column
  # already follows what the registration needs (#sync_status!), so this is
  # only a label for it, and lists, filters and counts can all work from the
  # column.
  #
  # - "Awaiting Participant" — the next step is the participant's (includes invited)
  # - "Awaiting Parent"      — the next step is their guardian's
  # - "Complete"             — everything done
  DISPLAY_STATUS = {
    "invited" => "Awaiting Participant",
    "in_progress" => "Awaiting Participant",
    "awaiting_guardian" => "Awaiting Parent",
    "complete" => "Complete",
    "withdrawn" => "Withdrawn",
    "rejected" => "Rejected"
  }.freeze
  DISPLAY_STATUSES = DISPLAY_STATUS.values.uniq.freeze

  def display_status
    DISPLAY_STATUS.fetch(status)
  end

  # { "Complete" => 12, "Awaiting Parent" => 3, ... } for a scope, in one query.
  def self.display_status_counts(scope = all)
    display_counts_from(scope.group(:status).count)
  end

  # The same, from status counts the caller already has.
  def self.display_counts_from(status_counts)
    status_counts.each_with_object(Hash.new(0)) do |(status, count), counts|
      counts[DISPLAY_STATUS.fetch(status)] += count
    end
  end

  # Returns a hash describing exactly where this participant is in the onboarding process.
  # { steps: [{ name:, done: }], blocking_step: "waiver" | nil }
  def onboarding_progress
    registration_requirements.progress
  end

  # What this registration still needs and who it's waiting on. Memoized: list
  # views ask several times per row. #reload doesn't clear it, so call
  # #reset_document_memoisation! if consents/travel/etc change mid-request and
  # a fresh answer is needed.
  def registration_requirements
    @registration_requirements ||= Registration::Requirements.new(self)
  end

  def food_safety_summary
    FoodSafetySummary.new(medical: medical, dietary: dietary)
  end

  def checked_in?
    if scans.loaded?
      scans.any? { |s| s.scan_context&.checks_in? }
    else
      scans.for_check_in.exists?
    end
  end

  # When the participant first checked in. Check-in is recorded as a Scan in a
  # checks_in context — scans are the only source of truth, so every reader goes
  # through here rather than at a column.
  def check_in_time
    if scans.loaded?
      scans.select { |s| s.scan_context&.checks_in? }.filter_map(&:scanned_at).min
    else
      scans.for_check_in.minimum(:scanned_at)
    end
  end

  def nfc_badge_assigned?
    nfc_badge_token.present? && nfc_badge_assigned_at.present?
  end

  def ensure_nfc_badge_token!
    return nfc_badge_token if nfc_badge_token.present?

    update!(nfc_badge_token: SecureRandom.uuid)
    nfc_badge_token
  end

  def assign_nfc_badge!(user:)
    update!(
      nfc_badge_assigned_at: Time.current,
      nfc_badge_assigned_by: user
    )
  end

  def reset_nfc_badge!
    update!(
      nfc_badge_token: SecureRandom.uuid,
      nfc_badge_assigned_at: nil,
      nfc_badge_assigned_by: nil
    )
  end

  # Self-declared airline UM service on either flight direction.
  def unaccompanied_minor_declared?
    !!((travel_inbound&.plane? && travel_inbound.is_unaccompanied_minor?) ||
      (travel_outbound&.plane? && travel_outbound.is_unaccompanied_minor?))
  end

  # Only verified UMs are surfaced to event admins and the Travel Calendar.
  def verified_unaccompanied_minor?
    unaccompanied_minor_declared? && um_approved?
  end

  # Emails the UM reviewer exactly once, and only after both pieces of
  # evidence are in: the participant's proof upload and the guardian's
  # double-confirmation of the airline booking.
  def request_um_review!
    return unless unaccompanied_minor_declared?
    return unless um_proof.attached?
    return if um_guardian_confirmed_at.blank?
    return if um_review_requested_at.present?

    update!(um_review_requested_at: Time.current)
    UmReviewMailer.review_request(participant_event: self).deliver_later
  end

  def approve_um!(user:)
    update!(um_status: :approved, um_verified_at: Time.current, um_verified_by: user)
  end

  def reject_um!(user:)
    update!(um_status: :rejected, um_verified_at: Time.current, um_verified_by: user)
  end

  # Whether the person behind this registration is banned, matched on the
  # participant's email and every Slack ID we know for them, including the
  # one recorded on the registration itself. A ban can land long after the
  # registration was created and nothing rejects it, so anything that acts
  # on a registration's own say-so (Slack channel invites) has to ask.
  def participant_banned?
    return false unless participant

    Ban.banned?(participant.email, slack_ids: Ban.slack_ids_for(participant) + [ slack_user_id ])
  end

  private

  def travel_calendar_event_ids
    [ event_id, saved_change_to_event_id&.first ]
  end

  # Uses the already-loaded consents when eager-loaded so per-row status
  # checks in list views don't issue a query each.
  def signed_consent_of_type?(type)
    if consents.loaded?
      consents.any? { |c| c.consent_type == type && c.status == "signed" }
    else
      consents.where(consent_type: type, status: "signed").exists?
    end
  end

  def participant_events_to_update
    [ self ]
  end

  def accept_invitations
    event.invitations.where(accepted_at: nil).for_email(participant.email).find_each(&:accept!)
  end

  def invite_to_slack_channel
    return if event.slack_channel_id.blank?

    InviteToEventSlackChannelJob.perform_later(id)
  end

  def participant_not_too_old
    return unless too_old_for_event?

    errors.add(:base, "You will be 19 or older during this event. Please contact event staff for assistance.")
  end

  # Whether an answer going missing is all that has kept this registration
  # out of complete since it was last there. Filling it back in isn't news:
  # they were confirmed before, so they don't get the confirmation email a
  # second time. Anything signed in the meantime is (see
  # #note_signature_outstanding).
  def reopened_for_data_only?
    reopening = last_transition_out_of_complete
    return false unless reopening&.caused_by_data_changed?

    !reopening.metadata[SIGNATURE_OUTSTANDING]
  end

  SIGNATURE_OUTSTANDING = "signature_outstanding".freeze

  def last_transition_out_of_complete
    registration_transitions.where(from_status: "complete").order(created_at: :desc).first
  end

  # The cause of a reopening only says what happened first. A waiver reset
  # or reissued while an answer is missing moves no status, so it leaves no
  # transition, and a date of birth change that brings in a guardian's whole
  # part is recorded as an answer changing. Every such change does come
  # through #sync_status!, so that is where it's noticed: once a signature
  # or the guardian's portal has been outstanding, the reopening is marked,
  # and completing again is confirmed by email.
  def note_signature_outstanding(requirements)
    return if onboarding_completed_at.blank?
    return unless requirements.unmet.any? { |requirement| requirement.kind == :document }

    reopening = last_transition_out_of_complete
    return if reopening.nil? || reopening.metadata[SIGNATURE_OUTSTANDING]

    reopening.update_columns(metadata: reopening.metadata.merge(SIGNATURE_OUTSTANDING => true))
  end

  def record_initial_transition
    pending = @pending_transition || {}
    registration_transitions.create!(
      to_status: status,
      cause: pending[:cause] || :created,
      actor: pending.key?(:actor) ? pending[:actor] : Current.user,
      metadata: pending[:metadata] || {}
    )
  end

  def record_status_transition
    pending = @pending_transition || {}
    from, to = saved_change_to_status
    cause = pending[:cause] || :untracked

    registration_transitions.create!(
      from_status: from,
      to_status: to,
      cause: cause,
      actor: pending.key?(:actor) ? pending[:actor] : Current.user,
      blocking_requirement: blocking_requirement_for_transition(pending[:requirements]),
      metadata: pending[:metadata] || {}
    )

    if cause.to_s == "untracked"
      Rails.logger.warn("[Registration] #{id} went #{from} -> #{to} outside #transition_to!")
    end
  end

  # What the registration is stuck on as it lands in its new status. A sync
  # hands over the requirements it derived. Anything else reads a fresh
  # copy: asking this one would load and cache associations the caller may
  # be about to change.
  def blocking_requirement_for_transition(requirements = nil)
    return if complete? || inactive?

    requirements ||= Registration::Requirements.new(self.class.find(id))
    requirements.blocking&.key
  end

  def rejection_change_must_be_authorized
    return unless will_save_change_to_status?
    return unless status_in_database == "rejected" || rejected?
    return if rejection_change_authorized

    errors.add(:status, "can only be changed to or from rejected by an event admin")
  end

  # The participant can be one an invitation just made, holding only an
  # address, so the Slack IDs known for anyone else under it count too.
  def participant_not_banned
    return unless participant
    return unless participant_banned? || Ban.banned?([], slack_ids: slack_ids_under_same_email)

    errors.add(:base, "#{participant.email} is banned from events")
  end

  def slack_ids_under_same_email
    Participant.where("LOWER(email) = ?", participant.email.to_s.downcase).includes(:user)
      .flat_map { |record| Ban.slack_ids_for(record) }
  end
end
