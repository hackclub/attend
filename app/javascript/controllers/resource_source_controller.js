import { Controller } from "@hotwired/stimulus"

export default class extends Controller {
  static targets = ["field"]

  connect() {
    this.toggle()
  }

  toggle() {
    const source = this.element.elements.source.value
    this.fieldTargets.forEach((field) => {
      const active = field.dataset.source === source
      field.classList.toggle("hidden", !active)
      field.querySelector("input").disabled = !active
    })
  }
}
