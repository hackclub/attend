import assert from "node:assert/strict"
import { readFile } from "node:fs/promises"
import test from "node:test"

const source = await readFile(new URL("../../app/javascript/controllers/visa_letter_type_controller.js", import.meta.url), "utf8")
const runnable = source.replace('import { Controller } from "@hotwired/stimulus"', "class Controller {}")
const { default: VisaLetterTypeController } = await import(`data:text/javascript;base64,${Buffer.from(runnable).toString("base64")}`)

test("only asks for details used by the requested letter and restores optional fields when cleared", () => {
  const input = {}
  const hint = {}
  const question = {
    dataset: { templates: "stipend sponsorship" },
    querySelector(selector) { return selector === "input" ? input : hint }
  }
  const controller = new VisaLetterTypeController()
  controller.choiceTarget = { value: "sponsorship" }
  controller.questionTargets = [ question ]
  controller.connect()
  assert.equal(question.hidden, false)
  assert.equal(input.required, true)
  assert.equal(hint.hidden, true)

  controller.choiceTarget.value = "default"
  controller.update()
  assert.equal(question.hidden, true)
  assert.equal(input.disabled, true)
  assert.equal(input.required, false)

  controller.choiceTarget.value = ""
  controller.update()
  assert.equal(question.hidden, false)
  assert.equal(input.disabled, false)
  assert.equal(input.required, false)
  assert.equal(hint.hidden, false)
})
