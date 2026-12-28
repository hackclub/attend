# Where a guardian proves an email address or phone number is theirs, with a
# one-time code, and gets back to every portal linked to it.
#
# As in Training::SignInsController, each code request gets a random nonce,
# kept in the session, and everything about the code lives server-side in
# Rails.cache under it. So replaying an old copy of the session cookie can't
# reset the attempt count, and the cookie looks the same whether or not the
# contact is one we hold. Codes sent to one contact are capped across this
# clock hour and the last, which bounds guesses however many browsers try.
class GuardianPortalCenterController < ApplicationController
  skip_before_action :set_current_attributes

  # Email codes are ours; phone codes are Twilio Verify's, 6 digits by default.
  CODE_DIGITS = { "email" => 8, "phone" => 6 }.freeze
  CODE_VALIDITY = 10.minutes
  SESSION_VALIDITY = 1.hour
  MAX_ATTEMPTS = 5
  MAX_SENDS_PER_HOUR = 5
  WRONG_CODE_MESSAGE = "That code doesn't match. Please check it and try again, or send a new one.".freeze

  # Pinned in the widget's data-action and checked against siteverify's response,
  # so a token solved on another Turnstile form cannot be replayed here.
  TURNSTILE_ACTION = "guardian_portal_code".freeze

  rate_limit to: 5, within: 15.minutes, only: :request_code,
             with: -> { redirect_to guardian_portal_center_path, alert: "Too many codes requested. Please wait a few minutes and try again." }
  rate_limit to: 10, within: 15.minutes, only: :verify,
             with: -> { redirect_to guardian_portal_center_path, alert: "Too many attempts. Please request a new code." }

  before_action :require_verified_contact, only: [ :show, :open_portal ]

  def new
    redirect_to guardian_portal_center_portals_path if verified_contact.present?
  end

  def request_code
    contact_type, contact_value = normalize_contact(params[:contact].to_s.strip)

    unless user_signed_in? || passed_turnstile?(contact_value)
      redirect_to guardian_portal_center_path, alert: "We couldn't verify that you're human. Please try again." and return
    end

    if contact_type.nil?
      redirect_to guardian_portal_center_path, alert: "Please enter a valid email address or phone number (including country code, e.g. +1 555 555 5555)." and return
    end

    if contact_type == "phone" && !TwilioVerifyService.available?
      redirect_to guardian_portal_center_path, alert: "Phone verification isn't available right now — please use your email address instead." and return
    end

    # Counted whether or not we hold the contact, so the cap gives nothing away.
    sends = Rails.cache.increment(sends_key(contact_value), 1, expires_in: 2.hours)
    previous_hour = Rails.cache.read(sends_key(contact_value, 1.hour.ago)).to_i
    if sends.nil? || sends + previous_hour > MAX_SENDS_PER_HOUR
      redirect_to guardian_portal_center_path, alert: "Too many codes requested for that contact. Please wait a while and try again." and return
    end

    pending = { "contact_type" => contact_type, "contact_value" => contact_value, "nonce" => SecureRandom.urlsafe_base64(24) }
    stored = { "contact_type" => contact_type, "contact_value" => contact_value }

    if contact_type == "email"
      code = SecureRandom.random_number(10**CODE_DIGITS["email"]).to_s.rjust(CODE_DIGITS["email"], "0")
      stored["digest"] = Digest::SHA256.hexdigest(code)
      stored["sent"] = deliver_email_code(contact_value, code)
    else
      # The channel depends only on the number and the admin setting, never on
      # whether we hold it, so it's safe to show on the next page.
      pending["channel"] = params[:channel] == "sms" ? "sms" : TwilioVerifyService.default_channel_for(contact_value)
      stored["sent"] = start_phone_verification(contact_value, pending["channel"])
    end

    Rails.cache.write(pending_key(pending["nonce"], "code"), stored, expires_in: CODE_VALIDITY)
    session[:gpc_verification] = pending

    redirect_to guardian_portal_center_verify_path
  end

  def verify_form
    @pending = session[:gpc_verification]

    unless @pending.present?
      redirect_to guardian_portal_center_path, alert: "Please enter your email address or phone number first." and return
    end

    @code_digits = CODE_DIGITS.fetch(@pending["contact_type"])
  end

  def verify
    pending = session[:gpc_verification]

    unless pending.present?
      redirect_to guardian_portal_center_path, alert: "Please enter your email address or phone number first." and return
    end

    nonce = pending["nonce"].to_s
    stored = nonce.present? ? Rails.cache.read(pending_key(nonce, "code")) : nil

    if stored.blank?
      session.delete(:gpc_verification)
      redirect_to guardian_portal_center_path, alert: "That code has expired. Please request a new one." and return
    end

    attempts = Rails.cache.increment(pending_key(nonce, "attempts"), 1, expires_in: CODE_VALIDITY)

    if attempts.nil? || attempts > MAX_ATTEMPTS
      Rails.cache.delete(pending_key(nonce, "code"))
      session.delete(:gpc_verification)
      redirect_to guardian_portal_center_path, alert: "Too many incorrect attempts. Please request a new code." and return
    end

    unless code_matches?(stored, params[:code].to_s.gsub(/\D/, ""))
      redirect_to guardian_portal_center_verify_path, alert: WRONG_CODE_MESSAGE and return
    end

    Rails.cache.delete(pending_key(nonce, "code"))
    Rails.cache.delete(pending_key(nonce, "attempts"))
    session.delete(:gpc_verification)
    session[:gpc_auth] = {
      "contact_type" => stored["contact_type"],
      "contact_value" => stored["contact_value"],
      "verified_at" => Time.current.to_i
    }

    redirect_to guardian_portal_center_portals_path
  end

  def show
    gpes = matching_links
      .preload(participant_event: [ :participant, :event ])

    # Withdrawn/rejected participants have nothing left for a guardian to do —
    # a pending portal for them would only dead-end on the withdrawn page.
    actionable = gpes.reject(&:completed?).reject do |gpe|
      gpe.participant_event.withdrawn? || gpe.participant_event.rejected?
    end

    @pending_portals = actionable.sort_by { |gpe| gpe.participant_event.event.starts_at || Time.current }
    @completed_portals = gpes.select(&:completed?).sort_by { |gpe| gpe.completed_at || gpe.updated_at }.reverse
  end

  # Verified guardians get a working link even when the emailed invite has
  # expired — proving ownership of the contact is a stronger check than the
  # 7-day window. It's a new link: the expired one stays dead.
  def open_portal
    gpe = matching_links.find(params[:id])

    redirect_to guardian_portal_path(token: gpe.live_invite_token!)
  end

  def destroy
    session.delete(:gpc_auth)
    session.delete(:gpc_verification)
    redirect_to guardian_portal_center_path, notice: "You've been signed out of the portal center."
  end

  private

  def verified_contact
    auth = session[:gpc_auth]
    return nil if auth.blank?

    if Time.current.to_i - auth["verified_at"].to_i > SESSION_VALIDITY
      session.delete(:gpc_auth)
      return nil
    end

    auth
  end
  helper_method :verified_contact

  def require_verified_contact
    return if verified_contact.present?

    redirect_to guardian_portal_center_path, alert: "Please verify your email address or phone number to view your portals."
  end

  def matching_links
    auth = verified_contact

    if auth["contact_type"] == "email"
      GuardianParticipantEvent.where(guardian_id: Guardian.where("LOWER(email) = ?", auth["contact_value"].downcase).select(:id))
    else
      GuardianParticipantEvent.opened_by_phone(auth["contact_value"])
    end
  end

  def normalize_contact(input)
    return nil if input.blank?

    if input.include?("@")
      return nil unless input.match?(URI::MailTo::EMAIL_REGEXP)

      [ "email", input.downcase ]
    else
      e164 = PhoneNormalizer.normalize(input)
      return nil unless e164

      [ "phone", e164 ]
    end
  end

  # Codes are only delivered when the contact matches a guardian on file, but
  # the response never says whether one matched — the portal center shouldn't
  # be usable to probe which emails or phone numbers we hold. Both return
  # whether a code went out; that stays in the cache.
  def deliver_email_code(email, code)
    guardian = Guardian.where("LOWER(email) = ?", email).first
    return false unless guardian

    GuardianMailer.portal_center_verification(email: email, code: code, guardian: guardian).deliver_later
    true
  end

  def start_phone_verification(phone, channel)
    return false unless GuardianParticipantEvent.opened_by_phone(phone).exists?

    StartGuardianPortalVerificationJob.perform_later(phone, channel)
    true
  end

  # Every failure answers the same way and takes the same steps, so neither the
  # message nor the time says whether a code went out. Phone codes live in
  # Twilio Verify, which is asked about a number we never texted too (it just
  # has no verification for it).
  def code_matches?(stored, code)
    return false unless code.length == CODE_DIGITS.fetch(stored["contact_type"])

    matched = if stored["contact_type"] == "phone"
      TwilioVerifyService.new.check(to: stored["contact_value"], code: code)
    else
      ActiveSupport::SecurityUtils.secure_compare(Digest::SHA256.hexdigest(code), stored["digest"].to_s)
    end

    matched && stored["sent"]
  rescue TwilioVerifyService::Error => e
    Rails.logger.error("[GuardianPortalCenter] #{e.message}")
    false
  end

  # Resending a code to the contact this browser is already verifying isn't
  # challenged again; any other contact is.
  def passed_turnstile?(contact_value)
    pending_contact = session.dig(:gpc_verification, "contact_value")
    return true if pending_contact.present? && pending_contact == contact_value

    TurnstileVerifier.verify(
      params["cf-turnstile-response"],
      remote_ip: request.remote_ip,
      action: TURNSTILE_ACTION
    )
  end

  def pending_key(nonce, part)
    "guardian_portal_center/pending/#{nonce}/#{part}"
  end

  # A fixed bucket per clock hour, so the cap's window can't be stretched by
  # requests that keep refreshing a sliding expiry.
  def sends_key(contact_value, at = Time.current)
    "guardian_portal_center/sends/#{Digest::SHA256.hexdigest(contact_value)}/#{at.to_i / 1.hour.to_i}"
  end
end
