# Building a registration site on Attend

This file is for a coding agent building a custom registration site for a
Hack Club event, with Attend as the backend. It is self-contained: you don't
need any other page to implement the integration. Follow it exactly. Where it
says "must", the integration is broken or unsafe otherwise.

Human-readable versions of the same material live at
`https://attend.hackclub.com/docs/whitelabel/overview`. The full machine-readable
API description is at `https://attend.hackclub.com/openapi.json` (tags
`Registration Site` and `Registration`).

## 1. What you are building

A website where a participant signs in, fills in their registration for one
event, signs documents, and submits. Attend stores every answer. Organizers
keep using the Attend dashboard.

You build: sign-in, the form (profile, travel, accommodation, health, guardian
details or emergency contacts), a hand-off to Attend's signing page, the code
of conduct and submit step, status screens, and a webhook receiver.

You do not build, and must not try to replace:

- The parent/guardian flow. Attend emails the guardian and they act on
  `attend.hackclub.com`. Your site only collects who the guardian is.
- Document signing. It happens on a page Attend hosts. You redirect to it.
- Emails. Attend sends all participant and guardian emails.
- Any storage of health, medical, dietary or accessibility answers. Send them
  to Attend and keep no copy.

## 2. Values you need from the organizers

Ask the human for these. Never invent them, and never commit them.

| Name | Example | Where it goes |
| --- | --- | --- |
| `ATTEND_BASE_URL` | `https://attend.hackclub.com/api/v1` | server and client |
| `ATTEND_EVENT` | `sunbeam-summer` (event slug or id) | server |
| `ATTEND_EVENT_API_KEY` | `attn_...` | server only, secret |
| `ATTEND_WEBHOOK_SECRET` | `whsec_...` | server only, secret |
| `HCA_CLIENT_ID` | from auth.hackclub.com | server |
| `HCA_CLIENT_SECRET` | from auth.hackclub.com | server only, secret |
| Site origin | `https://register.example.com` | must be listed on the event |

The organizers set these up on the event's **Settings > API access** page in
Attend: an event API key, the site's origins, and a webhook endpoint. The site
origin (scheme, host and port, no path) must be listed there or browser calls
and signing returns fail.

## 3. Rules that must hold

1. `ATTEND_EVENT_API_KEY`, `ATTEND_WEBHOOK_SECRET` and `HCA_CLIENT_SECRET` must
   never reach the browser, the repository, or logs.
2. Only the registration token (`attr_...`) may be given to the browser.
3. Never accept an email address or user id from the browser as proof of
   identity. Identity comes only from the Hack Club Auth access token your
   server obtained.
4. Never log or store: registration tokens, signing URLs, health answers,
   dates of birth, addresses, guardian details.
5. Render the form from the API's answers (`schema` and
   `registration.sections`), not from a hard-coded list. Sections differ by
   event and by the participant's age.
6. After every write, replace your copy of the overview with the
   `registration` object in the response.
7. Verify every webhook signature against the raw request body before using
   the payload.

## 4. Flow

```
Browser                     Your server                 Hack Club Auth        Attend
   |-- click "Sign in" -------->|                              |                 |
   |<-- redirect to authorize --|                              |                 |
   |------------------------------ sign in ------------------->|                 |
   |<----------------------------- redirect with code ---------|                 |
   |-- callback?code= --------->|-- POST /oauth/token -------->|                 |
   |                            |<-- access_token -------------|                 |
   |                            |-- POST /events/{event}/registration_sessions ->|
   |                            |<-- { token: "attr_...", registration } --------|
   |<-- session with token -----|                              |                 |
   |-- GET/PUT /registration/... (Authorization: Bearer attr_...) -------------->|
   |-- POST /registration/documents/signing_session --------------------------->|
   |<-- { url } ----------------------------------------------------------------|
   |== full-page redirect to url (Attend signing page) ========================>|
   |<== redirect to your return_url ============================================|
   |-- POST /registration/submit ---------------------------------------------->|
   |                            |<-- webhook: registration.status_changed ------|
```

## 5. Sign-in

### 5.1 Hack Club Auth (OAuth 2.0 authorization code)

- Authorize: `GET https://auth.hackclub.com/oauth/authorize` with `client_id`,
  `redirect_uri`, `response_type=code`, `scope=openid profile email`, `state`.
- Token: `POST https://auth.hackclub.com/oauth/token` with
  `grant_type=authorization_code`, `code`, `redirect_uri`, `client_id`,
  `client_secret`. Response contains `access_token`.
- You must generate a random `state`, store it in the user's session, and
  reject a callback whose `state` differs.
- The `email` scope is required.

### 5.2 Exchange for a registration token (server only)

```
POST {ATTEND_BASE_URL}/events/{ATTEND_EVENT}/registration_sessions
Authorization: Bearer {ATTEND_EVENT_API_KEY}
Content-Type: application/json

{ "hack_club_access_token": "<access_token>", "register": true }
```

`register: true` starts a registration for someone the event has not invited.
Omit it if the organizers say registration is invitation-only.

Success is `201`:

```json
{
  "token": "attr_...",
  "expires_at": "2026-10-01T16:00:00Z",
  "registration": { "id": "uuid", "status": "in_progress", "next_action": "complete_sections" }
}
```

Store `registration.id` against your user; webhooks identify registrations by
it. The token lasts 2 hours. Repeat this exchange on every sign-in; it returns
the same registration.

Failures have `{ "error": "...", "code": "..." }`:

| HTTP | code | Handle by |
| --- | --- | --- |
| 401 | `hack_club_token_invalid` | Restart sign-in |
| 403 | `banned` | Show the `error` text, nothing more |
| 403 | `held` | "Registration isn't open yet" |
| 403 | `inactive` | "Your registration was withdrawn. Contact the organizers" |
| 404 | `not_invited` | "You don't have an invitation" |
| 409 | `account_mismatch` | "Contact the organizers" |
| 422 | `hack_club_email_missing` | Bug: request the `email` scope |
| 503 | `hack_club_auth_unavailable` | Retry with backoff |

## 6. The Registration API

Base: `{ATTEND_BASE_URL}/registration`. Every request sends
`Authorization: Bearer attr_...`. No endpoint has an id in its path. Requests
and responses are JSON unless marked multipart. Do not send cookies
(`credentials: "omit"`).

### 6.1 Endpoints

| Method and path | Purpose |
| --- | --- |
| `GET /registration` | Overview: status, sections, next action |
| `GET /registration/schema` | The event's form: sections, select options, event details, branding, code of conduct |
| `GET /registration/profile` | Read profile |
| `PUT /registration/profile` | Save profile. Body `{ "profile": {...} }` |
| `POST /registration/profile/headshot` | Multipart, file field `headshot` (JPEG/PNG/WebP, max 10 MB) |
| `GET /registration/travel` | Read travel |
| `PUT /registration/travel` | Save travel. Body `{ "travel": { "inbound": {...}, "outbound": {...} } }` |
| `POST /registration/travel/um_proof` | Multipart, file field `um_proof` (photo or PDF, max 25 MB) |
| `GET /registration/accommodation` | Read accommodation |
| `PUT /registration/accommodation` | Save. Body `{ "accommodation": {...} }` |
| `GET /registration/health` | Read health answers |
| `PUT /registration/health` | Save. Body `{ "health": { "medical": {...}, "dietary": {...}, "accessibility": {...} } }` |
| `GET /registration/guardian` | Read guardian (minors only) |
| `PUT /registration/guardian` | Save. Body `{ "guardian": {...} }` |
| `GET /registration/emergency_contacts` | Read emergency contacts (adults only) |
| `PUT /registration/emergency_contacts` | Replace the list. Body `{ "emergency_contacts": [...] }` |
| `GET /registration/documents` | Documents and their signing state |
| `POST /registration/documents/signing_session` | Body `{ "return_url": "..." }`. Returns `{ "url", "expires_at" }` |
| `POST /registration/documents/optional/{id}` | Opt in to an optional document |
| `DELETE /registration/documents/optional/{id}` | Opt out |
| `POST /registration/submit` | Body `{ "code_of_conduct_accepted": true, "signature": "Full Name" }` |
| `DELETE /registration/session` | Sign out; the token stops working |

A section that does not apply answers `404` with code `not_applicable`.

### 6.2 The overview object

Returned by `GET /registration` and as `registration` in every write response.

```json
{
  "id": "uuid",
  "status": "in_progress",
  "submitted": false,
  "submitted_at": null,
  "waiting_on": "participant",
  "requires_guardian": false,
  "too_old": false,
  "locked": false,
  "can_submit": false,
  "next_action": "complete_sections",
  "event": { "id": "uuid", "slug": "sunbeam-summer", "name": "Sunbeam Summer", "starts_at": "...", "ends_at": "...", "timezone": "America/New_York" },
  "participant": { "id": "uuid", "email": "robin@example.com", "display_name": "Rob Example" },
  "identity_verification": { "status": "needs_submission", "url": "https://auth.hackclub.com/verifications/new" },
  "sections": [
    { "key": "profile", "complete": true, "editable": true },
    { "key": "travel", "complete": false, "editable": true },
    { "key": "accommodation", "complete": false, "editable": true },
    { "key": "health", "complete": false, "editable": true },
    { "key": "emergency_contacts", "complete": false, "editable": true },
    { "key": "documents", "complete": false, "editable": true }
  ],
  "requirements": [ { "key": "waiver", "done": false, "waiting_on": "participant" } ],
  "blocking_requirement": "profile",
  "guardian": null,
  "unaccompanied_minor": { "declared": false, "status": null, "proof_uploaded": false }
}
```

- `status`: `invited`, `in_progress`, `awaiting_guardian`, `complete`,
  `withdrawn`, `rejected`.
- Section keys: `profile`, `travel`, `accommodation`, `health`, `guardian`,
  `emergency_contacts`, `accounts`, `documents`. An event may omit `travel`,
  `accommodation` and `accounts`. A minor has `guardian`; an adult has
  `emergency_contacts`. Never both.
- `identity_verification`: `null` when the event doesn't require it or the
  registration is submitted. Otherwise `status` is `needs_submission`,
  `pending`, `ineligible`, `unavailable` or `verified`. Show it as soon as the
  form opens: a review can take a while. Attend looks the status up itself, so
  refetch the overview; don't sign the user in again.
- `guardian` (minors): `{ "added", "invited", "invited_at", "completed" }`.

Drive the UI from `next_action`:

| `next_action` | Screen |
| --- | --- |
| `complete_sections` | First section with `complete: false` (other than `documents`) |
| `sign_documents` | Button that starts a signing session (section 8) |
| `verify_identity` | Link to `identity_verification.url`; if its `status` is `pending`, say it's being reviewed |
| `submit` | Code of conduct and submit (section 9) |
| `wait_for_guardian` | "We've emailed your parent or guardian" |
| `wait` | "We're finishing things up" |
| `done` | "You're registered" |
| `contact_staff` | Too old for the event; show `schema.event.support_email` |
| `none` | Registration withdrawn or rejected; read-only |

### 6.3 The schema object

`GET /registration/schema` returns `{ "schema": {...} }` with:

- `event`: `id`, `slug`, `name`, `starts_at`, `ends_at`, `timezone`,
  `support_email`, `venue_name`, `location_city`, `location_country`,
  `notes` (`registration`, `address`, `tshirt`: organizer-written help text,
  may be null), `branding` (`colors`, `tokens`; may be null).
- `sections`: the section keys for this participant, in order.
- `age`: `{ "maximum_age_at_event_end": 18, "guardian_required_under": 18 }`.
- `options`: allowed values for `tshirt_size`, `engagement_preference`,
  `travel_arrangement_status`, `travel_mode`, `visa_status`, `gender_base`,
  `preferred_roommate_genders`, `diet_type`, `health_section_response`,
  `guardian_relationship`. Populate every select from these.
- `code_of_conduct`: `statement`, `code_of_conduct_url`,
  `safeguarding_policy_url`.
- `linked_accounts.required`: providers (for example `github`) that must be
  connected on Attend before submitting. Usually empty.

### 6.4 Profile

Writable fields: `legal_first_name`, `legal_last_name`, `preferred_name`,
`date_of_birth` (`YYYY-MM-DD`), `phone` (E.164, `+12025550100`), `pronouns`,
`address_line_1`, `address_line_2`, `city`, `state`, `postal_code`,
`country_of_residence` (ISO alpha-2 code or English name; returned as the
name), `tshirt_size`, `engagement_preference`, `engagement_notes`.

Read-only in responses: `email`, `headshot_url`, `locked_fields`,
`ignored_fields` (write responses only).

- Fields left out of a `PUT` are kept.
- The section is complete with legal first and last name, date of birth and
  t-shirt size.
- After saving a date of birth, re-render from the returned
  `registration.sections`: the participant may have become a minor or an adult.
- `409` with code `too_old`: the participant is 19 or older on the event's
  last day. The response still includes `profile` and `registration`. Show
  the message and stop.
- Fields named in `locked_fields` cannot be changed; disable those inputs.

### 6.5 Travel

`inbound` is travel to the event, `outbound` is travel home. Send both in one
`PUT`. Fields per direction:

`arrangement_status` (required: `not_arranged`, `provisional`, `confirmed`),
`mode` (`plane`, `train`, `car`, `bus`, `other`; required unless
`not_arranged`), `is_unaccompanied_minor`, `notes`, `visa_status`,
`train_departure_station`, `train_arrival_station`, `bus_departure_location`,
`bus_arrival_location`, `origin_address`, `other_details`, `departure_time`,
`arrival_time`, `expected_arrival_time`, `legs`.

Each item of `legs` (plane only): `id`, `flight_code`, `departure_airport`
(IATA), `arrival_airport` (IATA), `departure_time`, `departure_time_zone`,
`arrival_time`, `arrival_time_zone`, `confirmation_code`.

- Times are sent as wall-clock strings without an offset, `2026-10-01T14:30`.
  Leg times are local to the airport. Other times are local to the event.
  Responses return ISO 8601 with an offset.
- `legs` replaces the whole list. Include `id` for flights you keep. Omit the
  `legs` key to leave flights untouched.
- A `confirmed` journey requires details that depend on `mode`. Do not guess
  them: submit what the user entered and show the `errors` from a `422` beside
  the fields.
- If `is_unaccompanied_minor` is true on a confirmed plane journey, upload
  `um_proof` first or the save is refused.

### 6.6 Accommodation

Fields: `gender_base` (required: `female`, `male`, `non_binary`),
`is_transgender` (boolean), `gender_identity_other`,
`preferred_roommate_genders` (array; required when `gender_base` is
`non_binary` or `is_transgender` is true), `roommate_preferences`,
`roommate_exclusions`.

### 6.7 Health

All three parts are required in every `PUT`, each with `section_response`:
`details`, `nothing_to_add`, or `private` (only if listed in
`schema.options.health_section_response`).

- `medical`: `allergies`, `allergy_severity`, `has_anaphylaxis_risk`,
  `medical_conditions`, `medications`, `requires_refrigeration`,
  `emergency_action_plan`, `additional_notes`.
- `dietary`: `diet_type`, `intolerances`, `life_threatening_allergies`,
  `cross_contamination_risk`, `notes`.
- `accessibility`: `has_adhd`, `has_dyslexia`, `has_autism`,
  `neurodivergent_notes`, `uses_wheelchair`, `step_free_required`,
  `needs_large_print`, `needs_captioning`, `needs_sign_language`,
  `other_needs`, `mobility_needs`, `sensory_needs`, `communication_needs`,
  `religious_practices`, `distance_limitations`, `unavailable_times`,
  `light_sensitivity`, `noise_sensitivity`, `prayer_space_required`,
  `requires_private_space`, `strobe_sensitivity`.

Changing a part to `nothing_to_add` while it has details is refused unless
that part also carries `"clear_details": true`. Ask the user to confirm first.

### 6.8 Guardian (minors)

Fields: `first_name`, `last_name` (required), `email`, `phone` (E.164),
`relationship` (required; one of `schema.options.guardian_relationship`).

- The guardian's email must differ from the participant's.
- Saving does not email the guardian. Submitting does.
- Once the guardian has been emailed, their email cannot be changed here.

### 6.9 Emergency contacts (adults)

An array of 1 to 5: `id` (existing contacts only), `name` (required), `phone`
(required, E.164), `email`, `relationship`, `priority`. The array replaces the
list: a contact you omit is deleted.

## 7. Errors

Every Registration API error has this shape:

```json
{ "error": "Readable sentence", "code": "invalid", "errors": [ { "field": "gender_base", "message": "Please select your gender identity" } ] }
```

| HTTP | code | Handle by |
| --- | --- | --- |
| 401 | `unauthorized` | Token expired or ended: send the user through sign-in again |
| 403 | `inactive` | Withdrawn or rejected: read-only screens |
| 403 | `banned` | The session has ended. Show the `error` text and nothing more |
| 404 | `not_applicable` | Refetch the overview and re-render sections |
| 409 | `locked` | Refetch the overview; the section is no longer editable |
| 409 | `too_old` | Show the message; stop |
| 409 | `already_submitted` | Refetch the overview |
| 409 | `documents_paused` | Skip signing; allow submit |
| 409 | `needs_guardian_details` | Send the user to the guardian section |
| 422 | `invalid` | Show each `errors[].message` beside `errors[].field` |
| 422 | `steps_incomplete` | Go to the first of `sections` |
| 422 | `documents_unsigned` | Start a signing session |
| 422 | `guardian_missing` | Go to the guardian section |
| 422 | `emergency_contact_missing` | Go to emergency contacts |
| 422 | `accounts_missing` | Send the user to Attend to connect `providers` |
| 422 | `identity_unverified` | Link to `verification_url`; `verification_status` is as in the overview |
| 422 | `code_of_conduct_required` | Require the checkbox and typed name |
| 422 | `return_url_not_allowed` | Bug: the site's origin is not listed on the event |
| 429 | (plain text body) | Wait 60 seconds, then retry |

`errors[].field` may be dotted (`inbound.arrangement_status`,
`medical.allergies`). `error` and `message` texts are written for participants
and can be shown as they are.

Limits: 120 requests a minute per registration token. Save on leaving a
section, not on every keystroke.

## 8. Signing documents

1. `GET /registration/documents` returns
   `{ "documents": { "paused", "needs_guardian_details", "all_signed", "documents": [...], "optional_documents": [...] } }`.
   Each document has `id`, `name`, `kind`, `state`, `participant_signed`,
   `fully_signed`. States: `preparing`, `ready`, `upload_required`, `signed`,
   `failed`, `paused`, `needs_guardian_details`.
2. If `paused` is true, skip signing entirely.
3. Otherwise `POST /registration/documents/signing_session` with
   `{ "return_url": "https://<your origin>/<path>" }`. `return_url` must be on
   a listed origin.
4. Redirect the top-level window to the returned `url`. Do not use an iframe
   or a popup. Do not log the URL.
5. The user returns to `return_url` whether or not they finished. The URL has
   no result in it. Call `GET /registration/documents` and check `all_signed`.
6. A signing URL lasts 1 hour and is single-use once the user returns. Request
   a new one each time.

## 9. Submitting

1. Only offer submit when `registration.can_submit` is true.
2. Show `schema.code_of_conduct.statement` and both links. Require a checkbox
   and the participant's typed full name.
3. `POST /registration/submit` with
   `{ "code_of_conduct_accepted": true, "signature": "<typed name>" }`.
4. On success, re-render from the returned `registration`:
   - adult: usually `status: "complete"`, `next_action: "done"`.
   - minor: `status: "awaiting_guardian"`, `next_action: "wait_for_guardian"`,
     `locked: true`. Their answers can no longer be edited.
5. A refused submit changes nothing.

Before a minor submits, show a review of everything they entered and say that
it can't be changed afterwards.

## 10. Webhooks

Attend sends `POST` requests to the organizers' webhook URL on your server.

Headers:

```
Content-Type: application/json
Attend-Event: registration.status_changed
Attend-Delivery: <uuid>
Attend-Signature: t=<unix seconds>,v1=<hex>
```

Body:

```json
{
  "id": "uuid",
  "type": "registration.status_changed",
  "created_at": "2026-10-01T15:04:05Z",
  "event": { "id": "uuid", "slug": "sunbeam-summer" },
  "registration": {
    "id": "uuid",
    "participant_id": "uuid",
    "status": "complete",
    "previous_status": "awaiting_guardian",
    "cause": "guardian_completed",
    "waiting_on": null
  }
}
```

Types: `registration.created`, `registration.status_changed`, `webhook.test`
(no `registration` key). Payloads never contain personal details.

Verification (required):

1. Read the raw request body as bytes, before any JSON parsing.
2. Parse `t` and `v1` from `Attend-Signature`.
3. Reject if `t` is more than 300 seconds from now.
4. Compute `HMAC_SHA256(key = ATTEND_WEBHOOK_SECRET, message = t + "." + raw_body)`
   as lowercase hex.
5. Compare with `v1` in constant time. Reject with `400` on mismatch.

```js
import crypto from "node:crypto";

export function verifyAttendWebhook(rawBody, header, secret) {
  const parts = Object.fromEntries(header.split(",").map((p) => p.split("=")));
  const t = Number(parts.t);
  if (!t || Math.abs(Date.now() / 1000 - t) > 300) return false;
  const expected = crypto.createHmac("sha256", secret).update(`${parts.t}.${rawBody}`).digest("hex");
  const a = Buffer.from(parts.v1 ?? "", "hex");
  const b = Buffer.from(expected, "hex");
  return a.length === b.length && crypto.timingSafeEqual(a, b);
}
```

Handling:

- Respond `2xx` within 10 seconds; do slow work afterwards.
- Deliveries are retried up to 8 times over about 36 hours. A retry has the
  same `id`. Store handled ids and skip repeats.
- Deliveries may arrive out of order, and a status can move backwards
  (`complete` back to `in_progress` when organizers add a document). Store the
  latest status by `created_at`, don't assume a sequence.
- Look the registration up by `registration.id`, the id you stored at sign-in.

## 11. Browser calls

- Allowed only from origins listed on the event. Other origins get no CORS
  headers.
- Send `Authorization: Bearer attr_...` and, for JSON, `Content-Type:
  application/json`. Use `credentials: "omit"`.
- Keep the token in memory or an `HttpOnly` cookie your own server reads. Do
  not put it in `localStorage` or a URL.
- If you prefer, keep the token server-side and proxy the calls. The API
  behaves the same.

Minimal client:

```js
const BASE = "https://attend.hackclub.com/api/v1/registration";

export async function attend(token, method, path, body) {
  const response = await fetch(`${BASE}${path}`, {
    method,
    credentials: "omit",
    headers: {
      Authorization: `Bearer ${token}`,
      ...(body ? { "Content-Type": "application/json" } : {}),
    },
    body: body ? JSON.stringify(body) : undefined,
  });
  if (response.status === 204) return null;
  if (response.status === 429) throw Object.assign(new Error("Too many requests"), { code: "rate_limited" });
  const data = await response.json();
  if (!response.ok) throw Object.assign(new Error(data.error), { status: response.status, ...data });
  return data;
}
```

## 12. Acceptance checklist

Do not report the work as done until each of these has been exercised against
a test event:

- [ ] Adult: sign in, complete every section, sign documents, submit, reach
      `complete`.
- [ ] Minor: sign in, complete sections including guardian, sign, submit,
      reach `awaiting_guardian`; guardian completes on Attend; webhook moves
      your copy to `complete`.
- [ ] Changing the date of birth swaps `guardian` and `emergency_contacts`
      without a reload.
- [ ] An expired token (`401`) returns the user to sign-in and loses nothing.
- [ ] `too_old`, `inactive` and `locked` each show a sensible screen.
- [ ] Validation errors appear beside the right fields.
- [ ] A webhook with a wrong signature is rejected; a repeated `id` is ignored.
- [ ] No secret, token, signing URL or health answer appears in logs, the
      client bundle, the repository, error tracking or analytics.

## 13. What this API does not do

Say so to the human instead of working around these:

- Connecting GitHub or itch.io accounts (when `schema.linked_accounts.required`
  is not empty). Send the user to
  `https://attend.hackclub.com/onboarding/accounts?event_id=<schema.event.id>`.
- Anything on behalf of a guardian.
- Signing inside your own page.
- Changing or suppressing Attend's emails.
- Reading other participants, or anything about a participant other than the
  one the token belongs to.
- Tickets, check-in, rooming and messaging. Those stay in Attend.
