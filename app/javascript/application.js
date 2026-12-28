// Configure your import map in config/importmap.rb. Read more: https://github.com/rails/importmap-rails
import "@hotwired/turbo-rails"
import { Application } from "@hotwired/stimulus"
import { lazyLoadControllersFrom } from "@hotwired/stimulus-loading"
import { startToggleHidden } from "utils/toggle_hidden"
import { startConsoleConfirm } from "utils/console_confirm"
import { startTurboScriptNonce } from "utils/turbo_script_nonce"
import { startIncompleteDateTimeMessages } from "utils/incomplete_date_time"
import { startLoadingStates } from "utils/loading"
import { startUmami } from "utils/umami"

// Each controller is fetched the first time an element on the page names it.
lazyLoadControllersFrom("controllers", Application.start())

startToggleHidden()
startConsoleConfirm()
startTurboScriptNonce()
startIncompleteDateTimeMessages()
startLoadingStates()
startUmami()

// The incident form used to leave unfinished reports here, for whoever opened
// it next in this browser. Now it keeps them for one login only, in the tab
// (incident_report_controller.js), so remove any left behind.
try {
  localStorage.removeItem("incident_report_draft")
} catch (_e) {
  // storage turned off
}

if ("serviceWorker" in navigator) {
  navigator.serviceWorker.register("/service-worker", { scope: "/" })
}
