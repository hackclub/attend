# When a guardian portal link's token was minted, for the limit on how long one
# link can be kept alive by use (GuardianParticipantEvent::INVITE_MAX_LIFETIME).
# Links from before this column count from when they were last sent.
class AddInviteTokenIssuedAtToGuardianParticipantEvents < ActiveRecord::Migration[8.1]
  def change
    add_column :guardian_participant_events, :invite_token_issued_at, :datetime
  end
end
