class ImportBatchChannel < ApplicationCable::Channel
  def subscribed
    import_batch = ImportBatch.find_by(id: params[:import_batch_id])
    return reject unless import_batch

    # The import pages' own rule: the progress carries rows that failed.
    stream_while_allowed("import_batch_#{import_batch.id}") do |user|
      EventPolicy.new(user, import_batch.event).invite_participants?
    end
  end

  def unsubscribed
  end
end
