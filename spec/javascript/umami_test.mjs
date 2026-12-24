import assert from "node:assert/strict"
import test from "node:test"

globalThis.location = new URL("https://attend.example/admin/events")

const { beforeSend, cleanUrl, describeClick, isPrivateUrl, normalizePath, buttonLabel } =
  await import(new URL("../../app/javascript/utils/umami.js", import.meta.url))

// Just enough of a document for the meta tags umami.js reads.
function doc(metas = {}) {
  return {
    querySelector(selector) {
      const name = selector.match(/meta\[name="([^"]+)"\]/)?.[1]
      const value = metas[name]
      if (value === undefined) return null
      return typeof value === "object" ? value : { content: value }
    }
  }
}

function element(tagName, attrs = {}, { closest = () => null, ...props } = {}) {
  const el = {
    tagName,
    ...props,
    getAttribute: (name) => attrs[name] ?? null,
    hasAttribute: (name) => name in attrs
  }
  el.closest = (selector) => {
    if (selector.startsWith("a[href]") && ["A", "BUTTON", "SUMMARY"].includes(tagName)) return el
    return closest(selector)
  }
  return el
}

test("private addresses are recognised the way CredentialPaths recognises them", () => {
  for (const url of [
    "/guardian/portal/abc123",
    "/guardian/portals",
    "/event-invites/xyz",
    "/stop/12025550123-abcdef",
    "/slack/connect/token",
    "/passkit/api/v1/passes/sometoken",
    "/admin/event_invites/sometoken/welcome",
    "/onboarding?invite=abc",
    "https://attend.example/guardian/invite/abc"
  ]) {
    assert.equal(isPrivateUrl(url), true, url)
  }

  for (const url of [
    "/admin/events",
    "/dashboard",
    "/passkit/api/v1/passes/pass.type/serial",
    "/admin/event_invites",
    "https://elsewhere.example/guardian/portal/abc"
  ]) {
    assert.equal(isPrivateUrl(url), false, url)
  }
})

test("query values are dropped unless they are a filter or a tab", () => {
  assert.equal(
    cleanUrl("https://attend.example/admin/participants?q=Jo+Example&tab=travel&status=complete"),
    "https://attend.example/admin/participants?q=_&tab=travel&status=complete"
  )
  assert.equal(cleanUrl("/dashboard?q=Jo"), "/dashboard?q=_")
  assert.equal(cleanUrl("https://elsewhere.example/a?token=secret"), "https://elsewhere.example/a")
})

test("ids come out of paths used to name forms and downloads", () => {
  assert.equal(
    normalizePath("/admin/events/3f2b6a1c-5a8c-49d6-bbfe-4c7c56952726/participants/42/edit"),
    "/admin/events/:id/participants/:id/edit"
  )
  assert.equal(normalizePath("/admin/events/haven-boston/rooming"), "/admin/events/haven-boston/rooming")
})

test("beforeSend drops anything on a private page", () => {
  const payload = { url: "https://attend.example/dashboard", title: "Jo Example" }

  assert.equal(beforeSend("event", payload, doc({ "umami-private": "true" })), null)
  assert.equal(beforeSend("event", { url: "https://attend.example/guardian/portal/abc" }, doc()), null)
  assert.equal(beforeSend("event", null, doc()), null)
})

test("beforeSend swaps the title for the page name and cleans addresses", () => {
  const sent = beforeSend("event", {
    url: "https://attend.example/admin/participants/1?q=Jo",
    referrer: "/admin/participants?q=Jo&tab=all",
    title: "Jo Example – Attend",
    id: "someone-else"
  }, doc({ "umami-page": "admin/participants#show" }))

  assert.deepEqual(sent, {
    url: "https://attend.example/admin/participants/1?q=_",
    referrer: "/admin/participants?q=_&tab=all",
    title: "admin/participants#show"
  })
})

test("beforeSend blanks a referrer that was a private address", () => {
  const sent = beforeSend("event", { url: "https://attend.example/dashboard", referrer: "/guardian/portal/abc" }, doc())
  assert.equal(sent.referrer, "")
})

test("beforeSend sends whoever is signed in on this page", () => {
  const signedIn = doc({ "umami-user": { content: "user-1", dataset: { accountType: "staff" } } })

  assert.equal(beforeSend("event", { url: "/dashboard" }, signedIn).id, "user-1")
  assert.equal("id" in beforeSend("event", { url: "/dashboard", id: "user-1" }, doc()), false)
  assert.equal(beforeSend("identify", { url: "/dashboard", id: "user-2" }, doc()).id, "user-2")
})

test("errors keep their shape", () => {
  const sent = beforeSend("error", { url: "/admin/events", message: "boom", stack: "at x" }, doc())
  assert.deepEqual(sent, { url: "/admin/events", message: "boom", stack: "at x" })
})

test("clicks on links to Attend pages are left to pageviews", () => {
  assert.equal(describeClick(element("A", {}, { href: "https://attend.example/dashboard" })), null)
})

test("outbound, contact and download links are named without their address", () => {
  assert.deepEqual(
    describeClick(element("A", {}, { href: "https://github.com/hackclub/attend?ref=secret" })),
    { name: "outbound-link", data: { host: "github.com" } }
  )
  assert.deepEqual(
    describeClick(element("A", {}, { href: "mailto:someone@example.com" })),
    { name: "contact-link", data: { kind: "mailto" } }
  )
  assert.deepEqual(
    describeClick(element("A", {}, { href: "https://attend.example/admin/events/42/participants.csv" })),
    { name: "download", data: { file: "/admin/events/:id/participants.csv" } }
  )
  assert.deepEqual(
    describeClick(element("A", { download: "" }, { href: "https://attend.example/files/report" })),
    { name: "download", data: { file: "/files/report" } }
  )
})

test("buttons are named by what they do, not their text", () => {
  assert.deepEqual(
    describeClick(element("BUTTON", { "data-action": "click->modal#open keydown->modal#close" }, { type: "button" })),
    { name: "click", data: { button: "click->modal#open" } }
  )
  assert.equal(buttonLabel(element("BUTTON", { "data-umami-label": "export" })), "export")
  assert.equal(buttonLabel(element("BUTTON", {}, { id: "menu-toggle" })), "menu-toggle")
})

test("submit buttons and data-umami-event elements are left to other tracking", () => {
  assert.equal(describeClick(element("BUTTON", {}, { type: "submit", form: {} })), null)
  assert.equal(
    describeClick(element("BUTTON", {}, { type: "button", closest: (s) => (s === "[data-umami-event]" ? {} : null) })),
    null
  )
})
