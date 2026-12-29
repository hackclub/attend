module Admin
  class MessagesController < BaseController
    WITHDRAWN = "Withdrawn from review and back to a draft, so you can amend it and send it again.".freeze

    before_action :require_event_selected
    before_action :set_message, only: [ :show, :edit, :update, :destroy, :preview, :send_now, :cancel, :retry_failed, :retry_delivery, :send_to_new_recipients ]

    def index
      authorize current_event, :update?

      @messages = current_event.messages
        .includes(:sent_by_user, series_broadcast: :event_series)
        .order(created_at: :desc)
    end

    def show
      authorize current_event, :update?

      @deliveries = @message.message_deliveries
        .includes(:guardian, participant_event: { participant: :user })
        .order(:status, :created_at)
      @new_recipient_count = @message.can_send_to_new_recipients? ? @message.new_recipients.count : 0
    end

    def new
      authorize current_event, :update?

      @message = current_event.messages.new(
        audience: "confirmed_attendees",
        channels: [ "slack" ],
        body: ""
      )
    end

    def create
      authorize current_event, :update?

      @message = current_event.messages.new(message_params)
      @message.sent_by_user = current_user
      @message.status = :draft

      if @message.save
        respond_to do |format|
          format.html { redirect_to preview_admin_event_message_path(current_event, @message) }
          format.json do
            render json: {
              success: true,
              saved_at: Time.current.iso8601,
              update_url: admin_event_message_path(current_event, @message, format: :json),
              form_action: admin_event_message_path(current_event, @message),
              edit_url: edit_admin_event_message_path(current_event, @message)
            }
          end
        end
      else
        respond_to do |format|
          format.html { render :new, status: :unprocessable_entity }
          format.json { render json: { success: false, errors: @message.errors.full_messages }, status: :unprocessable_entity }
        end
      end
    end

    def edit
      authorize current_event, :update?

      if !(@message.draft? || @message.scheduled?)
        redirect_to admin_event_message_path(current_event, @message),
          alert: "Cannot edit a message that has already been sent."
      elsif @message.series_broadcast_id?
        redirect_to admin_event_message_path(current_event, @message),
          alert: "This message is a copy of a series broadcast. Edit the series broadcast instead."
      end
    end

    def update
      authorize current_event, :update?

      unless @message.draft? || @message.scheduled?
        redirect_to admin_event_message_path(current_event, @message),
          alert: "Cannot edit a message that has already been sent."
        return
      end

      if @message.update(message_params)
        respond_to do |format|
          format.html { redirect_to preview_admin_event_message_path(current_event, @message) }
          format.json { render json: { success: true, saved_at: Time.current.iso8601 } }
        end
      else
        respond_to do |format|
          format.html { render :edit, status: :unprocessable_entity }
          format.json { render json: { success: false, errors: @message.errors.full_messages }, status: :unprocessable_entity }
        end
      end
    end

    def preview
      authorize current_event, :update?

      unless @message.draft? || @message.scheduled?
        redirect_to admin_event_message_path(current_event, @message),
          alert: "Cannot preview a message that has already been sent."
        return
      end

      @recipients = @message.preview_recipients(limit: 20)
      # Registrations are listed by their participant's name; guardians carry
      # their own.
      @recipients = @recipients.preload(:participant) if @recipients.klass == ParticipantEvent
      @recipients = @recipients.load
      @total_count = @message.recipient_count_estimate
      # The channel previews fill placeholders in for the first recipient, so
      # staff see what one real person will get.
      @preview_recipient = @message.person_for(@recipients.first)
    end

    def destroy
      authorize current_event, :update?

      if @message.sending? || @message.completed?
        redirect_to admin_event_messages_path(current_event),
          alert: "Cannot delete a message that has been sent."
        return
      end

      @message.destroy
      redirect_to admin_event_messages_path(current_event), notice: "Draft deleted."
    end

    def send_now
      authorize current_event, :update?

      unless @message.draft? || @message.scheduled?
        redirect_to admin_event_message_path(current_event, @message),
          alert: "This message has already been sent."
        return
      end

      if @message.body.blank?
        redirect_to edit_admin_event_message_path(current_event, @message),
          alert: "Message body cannot be empty."
        return
      end

      if @message.scheduled_at.present? && @message.scheduled_at > Time.current
        if @message.schedule!(sender: current_user)
          redirect_to admin_event_message_path(current_event, @message),
            notice: "Message scheduled for #{@message.local_scheduled_at.strftime("%B %d, %Y at %l:%M %p %Z")}."
        elsif @message.errors.any?
          redirect_to edit_admin_event_message_path(current_event, @message), alert: @message.errors.full_messages.to_sentence
        elsif @message.pending_review?
          redirect_to admin_event_message_path(current_event, @message), alert: @message.held_notice
        else
          # Someone edited or sent it while it was being screened.
          redirect_to admin_event_message_path(current_event, @message),
            alert: "This message changed while it was being scheduled. Check it and try again."
        end
      elsif @message.send!(sender: current_user)
        redirect_to admin_event_message_path(current_event, @message),
          notice: "Message is being sent to #{helpers.pluralize(@message.recipient_count, "recipient")}."
      elsif @message.errors.any?
        redirect_to edit_admin_event_message_path(current_event, @message), alert: @message.errors.full_messages.to_sentence
      elsif @message.pending_review?
        redirect_to admin_event_message_path(current_event, @message), alert: @message.held_notice
      else
        # The lock inside send! found it already sent: a double-click or a
        # concurrent send beat us. Nothing changed, so nothing is audit-logged.
        redirect_to admin_event_message_path(current_event, @message),
          alert: "This message has already been sent."
      end
    end

    def cancel
      authorize current_event, :update?

      was_held = @message.pending_review?
      unless @message.cancel!
        redirect_to admin_event_message_path(current_event, @message),
          alert: "Only scheduled messages, or ones waiting for review, can be cancelled."
        return
      end

      redirect_to admin_event_message_path(current_event, @message),
        notice: was_held ? WITHDRAWN : "Scheduled message has been cancelled."
    end

    def retry_failed
      authorize current_event, :update?

      failed_count = @message.message_deliveries.failed.count
      if failed_count.zero?
        redirect_to admin_event_message_path(current_event, @message),
          alert: "No failed deliveries to retry."
        return
      end

      @message.message_deliveries.failed.update_all(status: "pending", error_message: nil)
      @message.update!(status: :sending)

      MessageDeliveryJob.perform_later(message_id: @message.id)

      redirect_to admin_event_message_path(current_event, @message),
        notice: "Retrying #{helpers.pluralize(failed_count, "failed delivery", plural: "failed deliveries")}..."
    end

    def retry_delivery
      authorize current_event, :update?

      delivery = @message.message_deliveries.find(params[:delivery_id])

      unless delivery.failed?
        redirect_to admin_event_message_path(current_event, @message),
          alert: "This delivery hasn't failed."
        return
      end

      delivery.update!(status: :pending, error_message: nil)
      SingleDeliveryJob.perform_later(delivery_id: delivery.id)

      redirect_to admin_event_message_path(current_event, @message),
        notice: "Retrying delivery to #{delivery.recipient_name}..."
    end

    # Stores an image dropped into the editor and returns the address the
    # editor puts in the body (see Message::ImageUpload).
    def upload_image
      authorize current_event, :update?

      upload = Message::ImageUpload.new(params[:file], event: current_event)
      if (error = upload.error)
        render json: { error: error }, status: :unprocessable_content
        return
      end

      render json: { location: rails_blob_path(upload.store!, only_path: true) }
    end

    def send_to_new_recipients
      authorize current_event, :update?

      unless @message.can_send_to_new_recipients?
        alert = @message.sent_at.blank? ? "This message hasn't been sent yet." : "This message is still sending."
        redirect_to admin_event_message_path(current_event, @message), alert: alert
        return
      end

      added = @message.send_to_new_recipients!
      notice = if added.zero?
        "No one new matches this audience."
      else
        "Sending to #{added} new #{"recipient".pluralize(added)}..."
      end

      redirect_to admin_event_message_path(current_event, @message), notice: notice
    end

    private

    def set_message
      @message = current_event.messages.find(params[:id])
    end

    def message_params
      permitted = params.require(:message).permit(:subject, :body, :audience, :scheduled_at, channels: [], participant_event_ids: [], group_ids: [])

      group_ids = (permitted.delete(:group_ids) || []).reject(&:blank?)
      pe_ids = permitted.delete(:participant_event_ids)

      filters = {}
      if permitted[:audience] == "specific_participants" && pe_ids.present?
        filters["participant_event_ids"] = pe_ids.reject(&:blank?)
      end
      filters["group_ids"] = group_ids if group_ids.any?

      permitted[:audience_filters] = filters
      permitted
    end
  end
end
