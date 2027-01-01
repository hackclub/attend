# The id of a scan that was deleted: undone by staff, or gone with its
# registration or scan point. Nothing else about the scan is kept. It lets a
# client that follows an event's scans (the app's reader monitor) drop a scan
# it is still showing (Api::V1::ScansController#index).
#
# Written by Scan when it is destroyed. Rows go with their event.
class ScanRemoval < ApplicationRecord
  self.implicit_order_column = "created_at"

  belongs_to :event

  scope :for_event, ->(event) { where(event_id: event.id) }
end
