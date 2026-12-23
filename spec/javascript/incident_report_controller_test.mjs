import assert from "node:assert/strict"
import { readFile } from "node:fs/promises"
import test from "node:test"

const source = await readFile(new URL("../../app/javascript/controllers/incident_report_controller.js", import.meta.url), "utf8")
const runnable = source.replace('import { Controller } from "@hotwired/stimulus"', "class Controller {}")
const { default: IncidentReportController } = await import(`data:text/javascript;base64,${Buffer.from(runnable).toString("base64")}`)

function buildStorage() {
  const items = new Map()
  return {
    items,
    getItem: (key) => items.has(key) ? items.get(key) : null,
    setItem: (key, value) => items.set(key, String(value)),
    removeItem: (key) => items.delete(key)
  }
}

function resetBrowser() {
  globalThis.sessionStorage = buildStorage()
  globalThis.localStorage = buildStorage()
  globalThis.document = { documentElement: { hasAttribute: () => false } }
}

function openForm(values = {}) {
  const fields = ["reporter_name", "summary", "details"].map((name) => ({
    name,
    type: "text",
    value: values[name] || "",
    listeners: {},
    addEventListener(type, listener) { this.listeners[type] = listener },
    enter(value) { this.value = value; this.listeners.input?.(); this.listeners.change?.() }
  }))
  const controller = new IncidentReportController()
  controller.persistTargets = fields
  controller.connect()

  return { controller, field: (name) => fields.find((field) => field.name === name) }
}

test("typing a report leaves nothing behind in the browser", () => {
  resetBrowser()
  openForm().field("summary").enter("Made-up summary")

  assert.equal(sessionStorage.items.size, 0)
  assert.equal(localStorage.items.size, 0)
  assert.equal(openForm().field("summary").value, "")
})

test("pressing Log in brings the report back once, under the details the account fills in", () => {
  resetBrowser()
  const { controller, field } = openForm()
  field("reporter_name").enter("Sam")
  field("summary").enter("Made-up summary")
  controller.saveForLogin()
  assert.equal(localStorage.items.size, 0)

  const signedIn = openForm({ reporter_name: "Sam Fictional" })
  assert.equal(signedIn.field("reporter_name").value, "Sam Fictional")
  assert.equal(signedIn.field("summary").value, "Made-up summary")

  assert.equal(openForm().field("summary").value, "")
})

test("a report left at the login for over 15 minutes is dropped", (t) => {
  resetBrowser()
  t.mock.timers.enable({ apis: ["Date"], now: 0 })
  const { controller, field } = openForm()
  field("summary").enter("Made-up summary")
  controller.saveForLogin()

  t.mock.timers.tick(15 * 60 * 1000)

  assert.equal(openForm().field("summary").value, "")
  assert.equal(sessionStorage.items.size, 0)
})
