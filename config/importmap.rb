# Pin npm packages by running ./bin/importmap
#
# Only what every page runs is preloaded: application.js and what it imports.
# Controllers load when an element on the page names them (see
# application.js), and bring their own imports from helpers/.

pin "application"
pin "leaflet", to: "https://cdn.jsdelivr.net/npm/leaflet@1.9.4/dist/leaflet-src.esm.js", preload: false
pin "@hotwired/turbo-rails", to: "turbo.min.js"
pin "@hotwired/stimulus", to: "stimulus.min.js"
pin "@hotwired/stimulus-loading", to: "stimulus-loading.js"
pin "@rails/actioncable", to: "actioncable.esm.js", preload: false
pin "@rails/activestorage", to: "activestorage.esm.js", preload: false
pin_all_from "app/javascript/utils", under: "utils"
pin_all_from "app/javascript/controllers", under: "controllers", preload: false
pin_all_from "app/javascript/helpers", under: "helpers", preload: false
pin_all_from "app/javascript/channels", under: "channels", preload: false
# The check-in scanner, imported on demand by scanner_controller.js.
pin_all_from "app/javascript/scanner", under: "scanner", preload: false
