class ImportBatchChannel < ApplicationCable::Channel
  def subscribed
    @import_batch_id, @event_id = ImportBatch.where(id: params[:import_batch_id]).pick(:id, :event_id)
    return reject unless @import_batch_id

    stream_while_allowed("import_batch_#{@import_batch_id}") { |user| allowed?(user) }
  end

  # The page asks once it's subscribed, in case the import moved on while it
  # was connecting. Rechecked like each delivery (RecheckedStreams).
  def refresh
    viewer = User.find_by(id: current_user.id)
    return unless viewer && allowed?(viewer)

    # Gone if another tab cancelled it.
    import_batch = ImportBatch.without_rows.find_by(id: @import_batch_id)
    transmit(import_batch.progress) if import_batch
  end

  def unsubscribed
  end

  private

  # The import pages' own rule: the progress carries rows that failed. The
  # event is read afresh, as it may have moved to a series this user isn't in.
  def allowed?(user)
    event = Event.find_by(id: @event_id)
    event.present? && EventPolicy.new(user, event).invite_participants?
  end
end
