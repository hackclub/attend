import { Controller } from "@hotwired/stimulus"

// Keeps what's typed into the incident form while a "Log in" button takes the
// reporter through Hack Club Auth and back, prompts HQ/Participant reporters to
// log in, and validates attachment sizes client-side.
//
// What they typed is confidential, and the computer may be shared. So a draft
// is only written when they press "Log in", stays in this tab's sessionStorage,
// is read back once and is ignored after 15 minutes, like
// refresh_draft_controller.js.
//
// The form sits behind a "what do you need?" question so support requests get sent
// to support before anyone starts typing a report.
export default class extends Controller {
  static targets = [
    "persist", "role", "loginPrompt", "fileInput", "fileError",
    "incidentType", "medicalQuestion", "emergencyServices", "priority", "priorityLock",
    "eventSelect", "gate", "supportPanel", "reportSection"
  ]
  static values = { signedIn: Boolean }

  static STORAGE_KEY = "incident_report_draft"
  static CHOICE_KEY = "incident_report_choice"
  static MAX_AGE_MS = 15 * 60 * 1000
  static MAX_FILE_BYTES = 25 * 1024 * 1024
  static MAX_FILE_COUNT = 10
  static PROMPT_ROLES = ["hq_employee", "participant"]

  connect() {
    // They already chose to report in this tab (e.g. coming back from the
    // Hack Club login), so don't ask again.
    if (this.choseReportThisSession()) this.showReport({ focus: false })
    // Turbo's cached preview is replaced by the real page, which restores.
    if (!document.documentElement.hasAttribute("data-turbo-preview")) this.restore()
    this.roleChanged()
    this.eventChanged()
    this.incidentTypeChanged()
  }

  chooseReport() {
    try {
      sessionStorage.setItem(this.constructor.CHOICE_KEY, "report")
    } catch (_e) {
      // ignore storage failures (private mode, quota)
    }
    this.showReport({ focus: true })
  }

  chooseSupport() {
    if (!this.hasSupportPanelTarget) return
    this.supportPanelTarget.classList.remove("hidden")
    this.supportPanelTarget.focus()
  }

  showReport({ focus }) {
    if (!this.hasReportSectionTarget) return
    if (this.hasGateTarget) this.gateTarget.classList.add("hidden")
    this.reportSectionTarget.classList.remove("hidden")
    if (focus) {
      const first = this.reportSectionTarget.querySelector("input:not([type=hidden]), select, textarea")
      this.reportSectionTarget.scrollIntoView({ block: "start" })
      first?.focus({ preventScroll: true })
    }
  }

  choseReportThisSession() {
    try {
      return sessionStorage.getItem(this.constructor.CHOICE_KEY) === "report"
    } catch (_e) {
      return false
    }
  }

  // Emergency priority is only offered for current/recent events (not custom/old ones).
  emergencyAllowed() {
    if (!this.hasEventSelectTarget) return true
    const opt = this.eventSelectTarget.selectedOptions[0]
    return !opt || opt.dataset.emergencyAllowed !== "false"
  }

  eventChanged() {
    if (!this.hasPriorityTarget) return
    const allowed = this.emergencyAllowed()
    const emergencyOption = this.priorityTarget.querySelector('option[value="s0"]')
    if (emergencyOption) emergencyOption.disabled = !allowed

    if (!allowed && this.priorityTarget.value === "s0") {
      this.priorityTarget.value = "s2"
    }
    this.emergencyServicesChanged()
  }

  saveForLogin() {
    const draft = {}
    this.persistTargets.forEach((el) => {
      if (!el.name) return
      if (el.type === "checkbox") {
        draft[el.name] = el.checked
      } else if (el.type === "tel" && el.iti) {
        // Save the full +country number, not the national digits on screen, so
        // the chosen country survives the login round-trip.
        draft[el.name] = el.iti.getNumber() || el.value
      } else {
        draft[el.name] = el.value
      }
    })
    try {
      sessionStorage.setItem(this.constructor.STORAGE_KEY, JSON.stringify({ savedAt: Date.now(), values: draft }))
    } catch (_e) {
      // ignore storage failures (private mode, quota)
    }
  }

  // Only fill fields that are currently empty so server-prefilled identity wins.
  restore() {
    const saved = this.takeDraft()
    if (!saved?.values || !(Date.now() - saved.savedAt < this.constructor.MAX_AGE_MS)) return

    const draft = saved.values
    this.persistTargets.forEach((el) => {
      if (!(el.name in draft)) return
      if (el.type === "checkbox") {
        el.checked = draft[el.name]
      } else if (draft[el.name] && !el.value) {
        el.value = draft[el.name]
      }
    })
  }

  // Whatever happens next, a draft is only ever read once.
  takeDraft() {
    try {
      const saved = sessionStorage.getItem(this.constructor.STORAGE_KEY)
      sessionStorage.removeItem(this.constructor.STORAGE_KEY)
      return JSON.parse(saved)
    } catch (_e) {
      return null
    }
  }

  incidentTypeChanged() {
    if (!this.hasMedicalQuestionTarget || !this.hasIncidentTypeTarget) return
    const isMedical = this.incidentTypeTarget.value === "medical_emergency"
    this.medicalQuestionTarget.classList.toggle("hidden", !isMedical)

    // The checkbox only applies to medical emergencies — reset it otherwise.
    if (!isMedical && this.hasEmergencyServicesTarget) {
      this.emergencyServicesTarget.checked = false
    }
    this.emergencyServicesChanged()
  }

  emergencyServicesChanged() {
    if (!this.hasPriorityTarget) return
    // Forcing emergency only applies when the chosen event still allows it.
    const force = this.hasEmergencyServicesTarget && this.emergencyServicesTarget.checked && this.emergencyAllowed()

    if (force) {
      this.priorityTarget.value = "s0"
      this.priorityTarget.disabled = true
    } else {
      this.priorityTarget.disabled = false
    }

    if (this.hasPriorityLockTarget) {
      this.priorityLockTarget.classList.toggle("hidden", !force)
    }
  }

  roleChanged() {
    if (!this.hasLoginPromptTarget) return
    const show =
      !this.signedInValue &&
      this.hasRoleTarget &&
      this.constructor.PROMPT_ROLES.includes(this.roleTarget.value)
    this.loginPromptTarget.classList.toggle("hidden", !show)
  }

  validateFiles() {
    if (!this.hasFileInputTarget || !this.hasFileErrorTarget) return
    const files = Array.from(this.fileInputTarget.files || [])
    let error = ""

    if (files.length > this.constructor.MAX_FILE_COUNT) {
      error = `Please attach at most ${this.constructor.MAX_FILE_COUNT} files.`
    } else {
      const tooBig = files.find((f) => f.size > this.constructor.MAX_FILE_BYTES)
      if (tooBig) error = `"${tooBig.name}" is larger than 25MB. Please attach a smaller file.`
    }

    if (error) {
      this.fileErrorTarget.textContent = error
      this.fileErrorTarget.classList.remove("hidden")
      this.fileInputTarget.value = ""
    } else {
      this.fileErrorTarget.classList.add("hidden")
    }
  }
}
