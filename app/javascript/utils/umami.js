// Usage analytics on Hack Club's self-hosted Umami (lib/umami_analytics.rb).
// This file loads the tracker (settings from app/views/shared/_umami.html.erb),
// with its own pageviews turned off, and decides what it sends.
//
// - A pageview after every render, not when Turbo pushes the new address:
//   Turbo does that before the page arrives, so the tracker would record the
//   old page's title against the new address.
// - The <title> is swapped for the page's controller#action (the umami-page
//   meta tag), since titles can hold a participant's name.
// - Pages with a private address (CredentialPaths.private_page?) send nothing.
//   The server leaves the tracker off them, but a Turbo visit from an ordinary
//   page keeps it loaded, so the umami-private meta tag and the address are
//   checked again before anything is sent.
// - Query values are dropped, except for a short list that only ever holds
//   filters and tabs. A search box's value is someone's name as often as not.
// - Signed-in people are sent as their user id (umami-user), nothing else.
//
// On top of pageviews: form submissions (with whether they worked), clicks on
// buttons, downloads, outbound and mailto/tel links (host or kind only), and
// Turbo's failed requests. The tracker adds JavaScript errors and page speed.
// An element with data-umami-event="name" is tracked by the tracker itself,
// under that name, so it is skipped here.

const PRIVATE_PATH = /^\/(?:guardian\/|event-invites\/|stop\/|slack\/connect\/|passkit\/api\/v1\/passes\/[^/?#]+\/?$|admin\/event_invites\/[^/?#]+\/(?:welcome|accept)(?:[/?#]|$))/

// Query parameters whose values are kept. Everything else keeps its name but
// loses its value.
const KEPT_QUERY_PARAMS = new Set([
  "tab", "page", "per_page", "status", "filter", "sort", "direction", "order",
  "view", "step", "scope", "kind", "type", "format", "section", "mode", "range",
  "event_id", "series_id", "stay_id", "role", "locale"
])

// UUIDs, numbers, and anything long enough to be a token: signed ids and
// base64 carry "=", "+", "%" and "." as well as word characters.
const ID_SEGMENT = /^(?:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}|\d+|[A-Za-z0-9_\-=+%.~]{20,})$/i

// An Active Storage address is itself a working link to the file (its signed
// id), and ends in the file's name, which can be a person's. Only the kind of
// link is kept: /rails/active_storage/blobs/redirect/<signed id>/<name> ->
// /rails/active_storage/blobs/redirect/:file.
const ACTIVE_STORAGE_PATH = /^(\/rails\/active_storage\/(?:blobs|representations|disk)(?:\/(?:redirect|proxy))?)\/.*$/

const DOWNLOAD_EXTENSION = /\.(?:csv|tsv|xlsx?|pdf|ics|pkpass|zip|vcf|apkg|json|txt|docx?)$/i
const DOWNLOAD_PATH = /\/(?:download|export)(?:s|_[a-z_]+)?(?:\/|$)/i
const DOWNLOAD_FORMATS = new Set(["csv", "tsv", "xlsx", "pdf", "ics", "zip", "vcf"])

function origin() {
  return globalThis.location?.origin || "https://localhost"
}

function parse(url) {
  try {
    return new URL(url, globalThis.location?.href || origin())
  } catch {
    return null
  }
}

export function isPrivateUrl(url) {
  const parsed = parse(url)
  if (!parsed) return false
  return parsed.origin === origin() && (PRIVATE_PATH.test(parsed.pathname) || parsed.searchParams.has("invite"))
}

// The address as Umami should see it: same-origin addresses keep their path
// and their filter/tab query values; anything else in the query is blanked,
// and other sites' addresses lose their query altogether.
export function cleanUrl(url) {
  const parsed = parse(url)
  if (!parsed) return url
  if (parsed.origin !== origin()) return `${parsed.origin}${parsed.pathname}`

  const query = new URLSearchParams()
  for (const [key, value] of parsed.searchParams) {
    query.append(key, KEPT_QUERY_PARAMS.has(key) ? value : "_")
  }
  const search = query.toString()
  const path = `${scrubFilePath(parsed.pathname)}${search ? `?${search}` : ""}`
  // A bare path stays a bare path: that's how the tracker sends same-origin
  // referrers, and errors' addresses.
  return String(url).startsWith("/") ? path : `${parsed.origin}${path}`
}

function scrubFilePath(path) {
  if (!path.startsWith("/rails/active_storage/")) return path
  return `${path.match(ACTIVE_STORAGE_PATH)?.[1] || "/rails/active_storage"}/:file`
}

// A path with its ids taken out, for naming forms and downloads:
// /admin/events/3f2b.../participants/42 -> /admin/events/:id/participants/:id.
export function normalizePath(path) {
  return scrubFilePath(String(path || "/"))
    .split("/")
    .map((segment) => (ID_SEGMENT.test(segment) ? ":id" : segment))
    .join("/")
}

function meta(doc, name) {
  return doc?.querySelector?.(`meta[name="${name}"]`) || null
}

export function isPrivatePage(doc = globalThis.document) {
  return Boolean(meta(doc, "umami-private")) || isPrivateUrl(globalThis.location?.href)
}

export function pageName(doc = globalThis.document) {
  return meta(doc, "umami-page")?.content || undefined
}

export function currentUser(doc = globalThis.document) {
  const tag = meta(doc, "umami-user")
  if (!tag?.content) return null
  return { id: tag.content, accountType: tag.dataset?.accountType || tag.getAttribute?.("data-account-type") || undefined }
}

// The tracker hands every payload through here (data-before-send) and sends
// whatever comes back; null drops it.
export function beforeSend(type, payload, doc = globalThis.document) {
  if (!payload || isPrivatePage(doc)) return null
  if (payload.url && isPrivateUrl(payload.url)) return null

  const cleaned = { ...payload }
  if (cleaned.url) cleaned.url = cleanUrl(cleaned.url)
  if (cleaned.referrer) {
    cleaned.referrer = isPrivateUrl(cleaned.referrer) ? "" : cleanUrl(cleaned.referrer)
  }
  if ("title" in cleaned) cleaned.title = pageName(doc) || ""

  // Who is signed in on this page, not whoever the tracker last identified:
  // someone may have signed out since, on a shared check-in phone.
  if (type !== "identify") {
    const user = currentUser(doc)
    if (user) cleaned.id = user.id
    else delete cleaned.id
  }

  return cleaned
}

function formInfo(form, submitter) {
  // getAttribute, not form.action: a field named "action" shadows that.
  const action = submitter?.getAttribute?.("formaction") || form.getAttribute?.("action") || globalThis.location?.href
  const override = form.querySelector?.('input[name="_method"]')?.value
  const method = (override || submitter?.getAttribute?.("formmethod") || form.getAttribute?.("method") || "get").toUpperCase()
  const path = parse(action)?.pathname || "/"
  return { form: `${method} ${normalizePath(path)}` }
}

function isDownload(link, url) {
  return link.hasAttribute("download") ||
    DOWNLOAD_EXTENSION.test(url.pathname) ||
    DOWNLOAD_PATH.test(url.pathname) ||
    DOWNLOAD_FORMATS.has(url.searchParams.get("format"))
}

// A name for a button that says what it does without its text, which can be
// a person's name ("Remove Jo"): its Stimulus action, id, name or the panel it
// controls.
export function buttonLabel(element) {
  const attr = (name) => element.getAttribute?.(name) || ""
  return attr("data-umami-label") ||
    attr("data-action").trim().split(/\s+/)[0] ||
    element.id ||
    attr("name") ||
    (attr("aria-controls") && `controls:${attr("aria-controls")}`) ||
    (element.closest?.("details") && "details") ||
    element.tagName?.toLowerCase() ||
    "button"
}

// What a click is worth recording as, or null for one that isn't (links to
// Attend pages show up as pageviews; submit buttons as form submissions).
export function describeClick(target) {
  const element = target?.closest?.("a[href], button, summary, [role='button']")
  if (!element || element.closest("[data-umami-event]")) return null

  if (element.tagName === "A") {
    const url = parse(element.href)
    if (!url) return null
    if (url.protocol === "mailto:" || url.protocol === "tel:" || url.protocol === "sms:") {
      return { name: "contact-link", data: { kind: url.protocol.slice(0, -1) } }
    }
    if (url.protocol !== "http:" && url.protocol !== "https:") return null
    if (url.origin !== origin()) return { name: "outbound-link", data: { host: url.host } }
    if (isDownload(element, url)) return { name: "download", data: { file: normalizePath(url.pathname) } }
    return null
  }

  if (element.tagName === "BUTTON" && (element.type === "submit" || element.type === "") && element.form) return null
  if (element.disabled) return null
  return { name: "click", data: { button: buttonLabel(element) } }
}

function umami() {
  return globalThis.window?.umami || null
}

function track(name, data = {}) {
  const tracker = umami()
  if (!tracker || isPrivatePage()) return
  try {
    tracker.track(name, { page: pageName(), ...data })
  } catch {
    // the tracker is someone else's code; never let it break a page
  }
}

let identified = null
const tracked = new WeakMap()

// One pageview per rendered page: Turbo swaps <body> on every visit, and a
// frame that advances the address changes location without one.
function trackPageview() {
  const tracker = umami()
  const body = document.body
  if (!tracker || !body || isPrivatePage()) return
  if (tracked.get(body) === location.href) return
  tracked.set(body, location.href)

  try {
    const user = currentUser()
    if (user && user.id !== identified) {
      identified = user.id
      tracker.identify(user.id, user.accountType ? { account_type: user.accountType } : {})
    }
    tracker.track()
  } catch {
    // as above
  }
}

// The tracker is added here, after attendUmamiBeforeSend exists, rather than
// by the server: it reports errors and page speed on its own schedule, and
// whatever it sends before the redaction above is in place goes out as it
// is. If this file never runs, the tracker never loads. The settings come
// from the umami-config meta tag (app/views/shared/_umami.html.erb).
function loadTracker() {
  const config = meta(document, "umami-config")
  if (!config?.dataset?.src || document.getElementById("umami-script")) return

  const script = document.createElement("script")
  script.id = "umami-script"
  script.async = true
  script.src = config.dataset.src
  const settings = {
    "website-id": config.dataset.websiteId,
    "auto-pageview": "false",
    "before-send": "attendUmamiBeforeSend",
    "exclude-hash": "true",
    performance: "true",
    errors: "true",
    environment: config.dataset.environment,
    release: config.dataset.release
  }
  for (const [name, value] of Object.entries(settings)) {
    if (value) script.setAttribute(`data-${name}`, value)
  }
  // It loads async, so it can arrive before or after the first turbo:load;
  // whichever comes second sends the pageview.
  script.addEventListener("load", trackPageview)
  document.head.append(script)
}

export function startUmami() {
  window.attendUmamiBeforeSend = (type, payload) => beforeSend(type, payload)
  loadTracker()

  document.addEventListener("turbo:load", trackPageview)
  document.addEventListener("turbo:frame-load", trackPageview)
  if (document.readyState !== "loading") trackPageview()

  // Turbo submits most forms itself and says how it went.
  document.addEventListener("turbo:submit-end", (event) => {
    const { formSubmission, success, fetchResponse } = event.detail || {}
    const form = formSubmission?.formElement
    if (!form || form.closest("[data-umami-event]")) return
    track("form-submit", { ...formInfo(form, formSubmission.submitter), success: Boolean(success), status: fetchResponse?.statusCode })
  })

  // The rest are ordinary submissions. Turbo, and our own controllers that
  // send a form with fetch, cancel the submit event; once it has finished
  // dispatching, a submit nobody cancelled is one the browser is sending.
  document.addEventListener("submit", (event) => {
    const form = event.target
    if (!form?.closest || form.closest("[data-umami-event]")) return
    const submitter = event.submitter
    setTimeout(() => {
      if (!event.defaultPrevented) track("form-submit", { ...formInfo(form, submitter), turbo: false })
    }, 0)
  }, true)

  document.addEventListener("click", (event) => {
    const click = describeClick(event.target)
    if (click) track(click.name, click.data)
  }, true)

  document.addEventListener("turbo:fetch-request-error", () => track("request-failed"))
  document.addEventListener("turbo:frame-missing", (event) => {
    track("frame-missing", { status: event.detail?.response?.status })
  })
}
