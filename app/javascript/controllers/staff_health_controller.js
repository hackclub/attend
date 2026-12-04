import { Controller } from "@hotwired/stimulus"

// Shows the health detail fields on the staff profile form only once someone
// says there's something to tell us. Without JavaScript they stay visible.
export default class extends Controller {
  static targets = ["choice", "details"]

  connect() {
    this.toggle()
  }

  toggle() {
    const chosen = this.choiceTargets.find((choice) => choice.checked)
    this.detailsTarget.hidden = chosen?.value !== "details"
  }
}
