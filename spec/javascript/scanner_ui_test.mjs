import assert from "node:assert/strict"
import { readFile } from "node:fs/promises"
import test from "node:test"

// ui.js imports through the importmap, which Node doesn't have.
const source = await readFile(new URL("../../app/javascript/scanner/ui.js", import.meta.url), "utf8")
const runnable = source.replace('import { html } from "utils/html"', "const html = String.raw")
const { createUi } = await import(`data:text/javascript;base64,${Buffer.from(runnable).toString("base64")}`)

function describe(displayStatus) {
  const element = { addEventListener() {} }
  globalThis.document = { getElementById: () => element, querySelectorAll: () => [] }
  const ui = createUi({ skin: { scanMessagePrefix: () => "" }, nfc: () => null })
  return ui.describeScan({
    participant: { display_name: "Robin Example", display_status: displayStatus },
    scan_context: { name: "Main door", checks_in: true },
    first_scan_in_context: true
  })
}

test("a complete registration is a success", () => {
  assert.equal(describe("Complete").tone, "success")
  assert.doesNotMatch(describe("Complete").message, /not complete/)
})

test("any other registration is a warning that says so", () => {
  for (const status of ["Awaiting Participant", "Awaiting Parent", "Withdrawn", "Rejected"]) {
    const scan = describe(status)
    assert.equal(scan.tone, "warning")
    assert.match(scan.message, /registration not complete/)
  }
})
