import { Controller } from "@hotwired/stimulus"

// Shared questions stay required. Only questions specific to some letters
// need to change when the applicant chooses a type.
export default class extends Controller {
  static targets = [ "choice", "question" ]

  connect() {
    this.update()
  }

  update() {
    const choice = this.choiceTarget.value
    for (const question of this.questionTargets) {
      const applies = question.dataset.templates.split(" ").includes(choice)
      const input = question.querySelector("input")
      question.hidden = choice !== "" && !applies
      input.disabled = question.hidden
      input.required = applies
      question.querySelector("span").hidden = applies
    }
  }
}
