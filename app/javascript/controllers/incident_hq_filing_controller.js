import { Controller } from "@hotwired/stimulus"

// S0 and S1 incidents are filed with Hack Club HQ when they're saved. This
// shows the callback-number fields only at those levels, and asks for
// confirmation before a save that files a report (an S0 rings HQ's phones).
//
// The section is only rendered while the incident has no HQ report, so the
// fields target being present means a save at S0/S1 will file one.
export default class extends Controller {
  static targets = ["severity", "fields"]

  connect() {
    this.toggle()
  }

  get level() {
    return this.hasSeverityTarget ? this.severityTarget.value : ""
  }

  filing() {
    return this.hasFieldsTarget && (this.level === "s0" || this.level === "s1")
  }

  toggle() {
    if (!this.hasFieldsTarget) return
    const on = this.filing()
    this.fieldsTarget.classList.toggle("hidden", !on)
    this.fieldsTarget.querySelectorAll("input, select").forEach((el) => { el.disabled = !on })
  }

  confirm(event) {
    if (!this.filing()) return
    const line = this.level === "s0"
      ? "S0 files a report with Hack Club HQ and rings their safeguarding team's phones right now. Continue?"
      : "S1 files a confidential report with Hack Club HQ's safeguarding team. Continue?"
    if (!window.confirm(line)) event.preventDefault()
  }
}
