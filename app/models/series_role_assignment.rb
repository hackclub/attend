class SeriesRoleAssignment < ApplicationRecord
  include AwaitsAcceptance

  self.implicit_order_column = "created_at"

  has_paper_trail

  belongs_to :user
  belongs_to :event_series

  enum :role, {
    owner: "owner",
    organizer: "organizer"
  }

  # Human-readable permission breakdown for each role, surfaced when adding or
  # reviewing series members. Keep in sync with the Pundit policies that
  # enforce access. Both roles act as event admins on every event in the
  # series; owners additionally manage the series itself.
  ROLE_DETAILS = {
    "owner" => {
      label: "Owner",
      summary: "Full control of this series and every event in it.",
      can: [
        "Edit the series name, logo, and banner",
        "Add and remove series members",
        "Create new events in this series",
        "Act as event admin on every event in the series"
      ],
      cannot: []
    },
    "organizer" => {
      label: "Organizer",
      summary: "Runs events within this series.",
      can: [
        "Create new events in this series",
        "Act as event admin on every event in the series"
      ],
      cannot: [
        "Edit the series itself",
        "Add or remove series members"
      ]
    }
  }.freeze

  # What removing a member took with it.
  Removal = Data.define(:event_roles, :api_tokens)

  # Takes this person off the series for good, along with what membership gave
  # them on its events: the event_admin role they hold on each one they
  # created, which the event's staff page says is inherited from the series,
  # and the API keys they issued for the series or its events. Other event
  # roles were given by hand, so those stay. A global admin keeps their keys,
  # as they could issue them anyway.
  #
  # `keep_earlier_roles` spares the event_admin roles they had confirmed before
  # this membership existed, for someone declining it: it didn't give them
  # those. Keys for those events stay with the roles.
  def remove!(keep_earlier_roles: false)
    transaction do
      destroy!

      events = event_series.events.to_a
      event_roles = user.event_role_assignments.event_admin.where(event: events).to_a
      event_roles.reject! { |role| !role.pending_acceptance? && role.created_at < created_at } if keep_earlier_roles
      event_roles.each(&:destroy!)
      api_tokens = events.flat_map { |event| event.revoke_api_tokens_issued_by_former_admin!(user) }
      unless user.global_admin?
        api_tokens += event_series.series_api_tokens.active.where(user: user).to_a.each(&:revoke!)
      end

      Removal.new(event_roles: event_roles, api_tokens: api_tokens)
    end
  end

  validates :role, presence: true
  validates :user_id, presence: true, uniqueness: { scope: :event_series_id }
  validates :event_series_id, presence: true

  # Series members act as event admins on every event in the series; the job
  # skips them if none of those events are still to come.
  after_create_commit do
    SyncAdminHelpSlackChannelJob.perform_later([ user_id ])
    SyncOrgSupportSlackChannelJob.perform_later([ user_id ])
  end
end
