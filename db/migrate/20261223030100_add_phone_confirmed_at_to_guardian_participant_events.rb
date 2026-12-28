# When the guardian last saved the phone number on file through this
# registration's own portal link. Until then the number is only what somebody
# else typed, so the portal center doesn't take it as proof of who they are.
class AddPhoneConfirmedAtToGuardianParticipantEvents < ActiveRecord::Migration[8.1]
  def change
    add_column :guardian_participant_events, :phone_confirmed_at, :datetime
  end
end
