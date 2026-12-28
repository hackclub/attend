module Api
  module V1
    class ScansController < BaseController
      include TravelPickupMarkable
      before_action :set_event
      before_action :require_event_access, only: [ :index ]
      # Scanning checks people in and undoing a scan checks them back out, so
      # read-only staff can list scans but not make or remove them.
      before_action :require_event_write_access, only: [ :create, :destroy ]
      # A check-in reader records scans for its own event and gets a much
      # smaller answer (reader_scan_json). It can't list or undo them.
      allows_reader only: :create

      before_action :validate_reader_filters, only: [ :index ]

      # Cap for `since` incremental syncs — a stale client cursor must not be
      # able to load the event's entire scan history in one request.
      SINCE_SYNC_LIMIT = 500

      # How far before `since` the list of removed scans reaches back. A scan
      # is deleted inside a transaction, so its removal can become visible a
      # moment after the time it carries, and a poll in between would never
      # hear of it. Hearing of the same removal twice costs a client nothing.
      REMOVAL_OVERLAP = 30.seconds

      UUID_FORMAT = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

      def index
        sync_cutoff = Time.current
        scans = Scan.for_event(@event)
          .includes(:user, :scan_context, :reader, participant_event: :participant)
          .recent
          .where("scans.created_at <= ?", sync_cutoff)

        if params[:scan_context_id].present?
          scans = scans.where(scan_context_id: params[:scan_context_id])
        end

        # The reader monitor's filters. Without one, a busy event's latest
        # scans can hold none a reader made.
        scans = scans.made_by_reader if readers_only?
        scans = scans.where(reader_id: params[:reader_id]) if params[:reader_id].present?
        scans = scans.made_by_token_reader(params[:reader_slug]) if params[:reader_slug].present?

        since = Time.zone.parse(params[:since]) if params[:since].present?
        if params[:since].present?
          # Oldest-first within the window so a truncated page is a resumable
          # prefix — synced_at then points at the last delivered scan and the
          # client's next poll picks up exactly where this one stopped.
          scans = scans.reorder(created_at: :asc)
            .where("scans.created_at > ?", since)
            .limit(SINCE_SYNC_LIMIT)
        else
          scans = scans.limit(100)
        end

        scans = scans.to_a
        truncated = params[:since].present? && scans.size == SINCE_SYNC_LIMIT
        synced_at = truncated ? scans.last.created_at : sync_cutoff
        earliest = Scan.earliest_by_person_and_context(scans)

        render json: {
          scans: scans.map { |scan|
            first = earliest[[ scan.participant_event_id, scan.scan_context_id ]] || scan
            scan_json(scan, first_scan_in_context: first.id == scan.id, first_scanned_at: first.scanned_at)
          },
          # Scans deleted since the client last asked, whatever filter it
          # sent: it drops the ones it holds and ignores the rest. Empty
          # without `since`, where the list is already the current state.
          removed_scan_ids: since ? removed_scan_ids(since, synced_at) : [],
          has_more: truncated,
          synced_at: synced_at.iso8601(6)
        }
      end

      def destroy
        participant_event = @event.participant_events
          .includes(:participant, scans: :scan_context)
          .find_by(id: params[:id])

        participant_event ||= @event.participant_events
          .joins(:participant)
          .includes(:participant, scans: :scan_context)
          .find_by(participants: { id: params[:id] })

        unless participant_event
          return render json: { error: "Participant not found for this event" }, status: :not_found
        end

        scan_context = if params[:scan_context_id].present?
          @event.scan_contexts.find_by(id: params[:scan_context_id])
        end
        if params[:scan_context_id].present? && !scan_context
          return render json: { error: "Invalid scan context" }, status: :unprocessable_entity
        end

        context_name = params[:scan_context_id].present? ? scan_context.name : "all contexts"
        deleted_count = nil

        participant_event.with_lock do
          scans_to_delete = if scan_context
            participant_event.scans.where(scan_context: scan_context)
          else
            participant_event.scans
          end
          deleted_count = scans_to_delete.count

          # Deleting the scans is the whole undo — check-in state is derived from
          # them (ParticipantEvent#check_in_time).
          scans_to_delete.destroy_all
        end

        # Audit log the undo action
        AuditLog.log!(
          action: "undo_check_in",
          record: participant_event,
          actor: current_user,
          event: @event,
          changed_fields: {},
          metadata: {
            deleted_scans: deleted_count,
            scan_context_id: params[:scan_context_id],
            scan_context_name: context_name,
            participant_name: participant_event.participant.display_name
          }
        )

        render json: {
          success: true,
          deleted_scans: deleted_count,
          participant_event_id: participant_event.id,
          scan_context_id: params[:scan_context_id]
        }
      end

      # The mobile app sends X-Attend-Scanner with the version of its scanner.
      # Before version 2 it can't read a signed check-in code (CheckinCode):
      # it calls one an unrecognised QR code and never sends it here, so once
      # tickets are signed it would fail at the door without anyone being told
      # why. Those installs are refused every scan instead, with a message the
      # app shows as is, until they update. API keys and other clients send
      # whatever ids they like and are left alone.
      SIGNED_CODE_SCANNER_VERSION = 2
      UPDATE_REQUIRED_MESSAGE = "Update the Attend app to keep scanning. This version can't read the new tickets.".freeze

      def create
        if mobile_scanner_too_old?
          return render json: { error: UPDATE_REQUIRED_MESSAGE, update_required: true }, status: :upgrade_required
        end

        scan_contexts = @event.scan_contexts.to_a

        if scan_contexts.empty?
          return render json: { error: "No scan context configured for this event" }, status: :unprocessable_entity
        end

        if params[:scan_context_id].present?
          scan_context = scan_contexts.find { |c| c.id == params[:scan_context_id] }
          unless scan_context
            return render json: { error: "Invalid scan context" }, status: :unprocessable_entity
          end
        elsif (readers_own = current_reader && scan_contexts.find { |c| c.id == current_reader.scan_context_id })
          # A reader that names no scan point means its own.
          scan_context = readers_own
        elsif scan_contexts.size == 1
          scan_context = scan_contexts.first
        else
          return render json: { error: "scan_context_id is required when multiple contexts exist" }, status: :unprocessable_entity
        end

        # Determine scan source and find participant_event
        scan_source = "qr"
        participant_event = nil

        # First, try NFC badge token lookup if provided
        if params[:badge_token].present?
          participant_event = NfcTokenResolver.call(event: @event, token: params[:badge_token])
          scan_source = "nfc" if participant_event
        end

        # Fall back to participant identifier lookup (QR code flow)
        if participant_event.nil? && params[:participant_id].present?
          participant_event = ScanParticipantResolver.call(
            event: @event,
            identifier: params[:participant_id],
            includes: [ :participant, :medical, :dietary, :safeguarding_info ]
          )
        end

        # Manual search-based scan. A reader has no way to search.
        scan_source = "manual" if params[:source] == "manual" && !current_reader

        unless participant_event
          return render json: { error: "Participant not found for this event" }, status: :not_found
        end

        # `scanned_at` is the client's claim for when the scan happened; the
        # recorder bounds it as it does the admin scanner's.
        result = ScanRecorder.call(
          participant_event: participant_event,
          user: current_user,
          scan_context: scan_context,
          client_scanned_at: params[:scanned_at],
          client_sent_at: params[:client_sent_at],
          client_scan_id: params[:client_scan_id],
          source: scan_source,
          reader: current_reader
        )

        # These also run on a retry of the first scan, in case the first
        # attempt saved the scan and then failed before finishing them. Both
        # are idempotent.
        first_in_context = result.first_scan_in_context?

        # Mark travel pickup for travel or check-in contexts on first scan in that context
        if (scan_context.is_travel_pickup? || scan_context.checks_in?) && first_in_context
          mark_travel_pickup(participant_event, current_user)
        end

        if scan_context.is_travel_pickup? || scan_context.checks_in?
          TravelCalendar::JourneyCache.clear(@event)
        end

        # Auto-generate NFC badge token on first check-in if NFC is enabled
        if @event.nfc_badges_enabled? && scan_context.checks_in? && first_in_context
          participant_event.ensure_nfc_badge_token!
        end

        if current_reader
          return render json: reader_scan_json(result, participant_event)
        end

        render json: {
          success: true,
          outcome: result.outcome,
          first_scan_in_context: result.first_scan_in_context?,
          first_scanned_at: result.first_scanned_at.iso8601,
          deduplicated: result.deduplicated?,
          scan: scan_json(result.scan, first_scan_in_context: result.first_scan_in_context?, first_scanned_at: result.first_scanned_at),
          scan_context: scan_context_json(result.scan.scan_context),
          participant: participant_detail_json(participant_event.reload)
        }
      rescue ScanRecorder::ClientScanIdConflict, ScanRecorder::InactiveRegistration, ActiveRecord::RecordInvalid, CheckinCode::Invalid => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      private

      def mobile_scanner_too_old?
        CheckinCode.signing_enabled? &&
          @current_token.is_a?(MobileToken) &&
          request.headers["X-Attend-Scanner"].to_i < SIGNED_CODE_SCANNER_VERSION
      end

      def set_event
        @event = Event.find(params[:event_id])
      end

      def require_event_access
        require_event_access!(@event)
      end

      def require_event_write_access
        return require_reader_event!(@event) if current_reader

        require_event_write_access!(@event)
      end

      def readers_only?
        ActiveModel::Type::Boolean.new.cast(params[:readers_only]) == true
      end

      # A reader_id that isn't an id would be read as "no reader" and answer
      # with every scan a person made, so both filters are checked first.
      def validate_reader_filters
        if params[:reader_id].present? && !params[:reader_id].to_s.match?(UUID_FORMAT)
          return render_error("reader_id must be a reader's id")
        end

        if params[:reader_slug].present? && !Scan.reader_slug?(params[:reader_slug])
          render_error("reader_slug must be lower-case letters, digits and dashes, at most #{Scan::READER_SLUG_MAX_LENGTH} characters")
        end
      end

      # Ids only: a scan that is gone has nothing else to say. Bounded by the
      # same window as the scans beside it, so a truncated page's next poll
      # picks the rest up.
      def removed_scan_ids(since, synced_at)
        ScanRemoval.for_event(@event)
          .where(created_at: (since - REMOVAL_OVERLAP)..synced_at)
          .order(:created_at)
          .pluck(:scan_id)
      end

      # `first_scan_in_context` and `first_scanned_at` say where the scan
      # stands now, not when it was made: a scan stops being the first when an
      # older one arrives late from an offline device, and becomes the first
      # when the one before it is undone.
      def scan_json(scan, first_scan_in_context:, first_scanned_at:)
        {
          id: scan.id,
          # Off the registration, which a list preloads: scan.participant
          # is a query per scan.
          participant_id: scan.participant_event.participant_id,
          participant_event_id: scan.participant_event_id,
          scanned_at: scan.scanned_at.iso8601,
          scanned_by: @event.worker_hidden_from?(scan.user, current_user) ? scan.user.email : scan.user.name,
          client_scan_id: scan.client_scan_id,
          source: scan.source,
          # The check-in reader that made the scan; null when a person did.
          # scanned_by is then the staff member answering for that reader.
          reader: scan.reader && { id: scan.reader.id, name: scan.reader.name },
          scan_context: scan_context_json(scan.scan_context),
          first_scan_in_context: first_scan_in_context,
          first_scanned_at: first_scanned_at.iso8601,
          created_at: scan.created_at.iso8601
        }
      end

      # What a check-in reader gets back. It shows the answer to the person
      # in front of it and to the queue behind them, and its token is assumed
      # to leak one day, so this is only what its screen displays: no contact
      # details, no medical flags, no ids beyond the registration's, nothing
      # about who else scanned them. New fields are added here on purpose,
      # never by sharing participant_detail_json.
      def reader_scan_json(result, participant_event)
        groups = current_reader.shows_groups? ? participant_event.groups.ordered : []
        participant = {
          participant_event_id: participant_event.id,
          display_name: participant_event.participant.display_name,
          groups: groups.map { |g| { name: g.name, color: g.normalized_color } }
        }
        # Left out, not false, unless the reader is set to show it: the reader
        # says nothing for a missing key, and never "No".
        if current_reader.shows_freedom_waiver?
          participant[:freedom_waiver_granted] = participant_event.safeguarding_info&.freedom_waiver_granted || false
        end

        {
          success: true,
          outcome: result.outcome,
          first_scan_in_context: result.first_scan_in_context?,
          first_scanned_at: result.first_scanned_at.iso8601,
          deduplicated: result.deduplicated?,
          participant: participant
        }
      end

      def scan_context_json(scan_context)
        return nil unless scan_context

        {
          id: scan_context.id,
          name: scan_context.name,
          checks_in: scan_context.checks_in,
          is_travel_pickup: scan_context.is_travel_pickup,
          is_airport: scan_context.is_travel_pickup
        }
      end

      def participant_detail_json(pe)
        participant = pe.participant
        medical = pe.medical
        dietary = pe.dietary
        safeguarding = pe.safeguarding_info

        {
          participant_id: participant.id,
          participant_event_id: pe.id,
          display_name: participant.display_name,
          full_name: participant.full_name,
          email: participant.email,
          slack_user_id: participant.slack_user_id,
          # Omitted, not nulled, for PII-restricted roles — the same contract
          # as Api::V1::ParticipantsController#participant_json.
          **(current_user.can_view_participant_pii?(@event) ? { phone: participant.phone } : {}),
          pronouns: participant.pronouns,
          headshot_url: headshot_url_for(participant),
          tshirt_size: participant.tshirt_size,
          status: pe.status,
          checked_in_at: pe.check_in_time&.iso8601,
          updated_at: pe.updated_at.iso8601,

          # The flags go to everyone who can scan, as they do on the web
          # scanner. The free text behind them follows the caller's role.
          has_anaphylaxis_risk: medical&.has_anaphylaxis_risk || false,
          requires_refrigeration: medical&.requires_refrigeration || false,
          cross_contamination_risk: dietary&.cross_contamination_risk || false,
          **medical_detail_json(pe, medical, dietary),

          **(safeguarding_detail_visible?(pe) ? { freedom_waiver_granted: safeguarding&.freedom_waiver_granted || false } : {}),
          high_support_flag: safeguarding&.high_support_flag || false,
          can_leave_unaccompanied: safeguarding&.can_leave_unaccompanied || false,

          waiver_signed: pe.waiver_signed?,

          nfc_badge_token: pe.event.nfc_badges_enabled? ? pe.ensure_nfc_badge_token! : nil,
          nfc_badge_assigned: pe.nfc_badge_assigned?,

          groups: pe.event.groups_enabled? ? pe.groups.ordered.map { |g| { id: g.id, name: g.name, color: g.normalized_color } } : [],
          scans_by_context: scans_by_context_json(pe)
        }
      end

      # Keys the caller's role doesn't cover are left out rather than sent as
      # null, so the app can tell "not permitted" from "nothing on file".
      # Full medical detail (MedicalPolicy#show_full_details?) adds conditions
      # and medications; the limited view (#show_limited?, ops) stops at
      # allergies and dietary needs.
      def medical_detail_json(pe, medical, dietary)
        level = medical_detail_level(pe)
        return {} unless level

        detail = {
          allergies: medical&.allergies,
          diet_type: dietary&.diet_type,
          life_threatening_allergies: dietary&.life_threatening_allergies
        }
        return detail unless level == :full

        detail.merge(
          medical_conditions: medical&.medical_conditions,
          medications: medical&.medications
        )
      end

      def medical_detail_level(pe)
        # Series members act as event admins on every event in their series,
        # but hold no event role for the policy to find.
        return :full if current_user.series_member_for_event?(@event)

        policy = MedicalPolicy.new(current_user, Medical.new(participant_event_id: pe.id))
        if policy.show_full_details?
          :full
        elsif policy.show_limited?
          :limited
        end
      end

      def safeguarding_detail_visible?(pe)
        SafeguardingInfoPolicy.new(current_user, SafeguardingInfo.new(participant_event_id: pe.id)).show_full_details?
      end

      def scans_by_context_json(participant_event)
        scans = participant_event.scans.sort_by(&:scanned_at)
        scans.group_by(&:scan_context).filter_map do |context, context_scans|
          next unless context

          {
            scan_context_id: context.id,
            scan_context_name: context.name,
            checks_in: context.checks_in,
            is_travel_pickup: context.is_travel_pickup,
            is_airport: context.is_travel_pickup,
            scan_count: context_scans.size,
            first_scanned_at: context_scans.first&.scanned_at&.iso8601,
            last_scanned_at: context_scans.last&.scanned_at&.iso8601
          }
        end
      end

      def headshot_url_for(participant)
        return nil unless participant.headshot.attached?

        path = Rails.application.routes.url_helpers.rails_storage_proxy_path(participant.headshot, only_path: true, expires_at: headshot_url_expiry)
        "#{request.protocol}#{request.host_with_port}#{path}"
      rescue StandardError => e
        Rails.logger.error("Failed to generate headshot URL: #{e.message}")
        nil
      end
    end
  end
end
