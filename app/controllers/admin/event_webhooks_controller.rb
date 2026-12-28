module Admin
  # The dashboard's side of an event running its own registration site: the
  # site's origins and the event's webhook endpoints. The same things the API
  # offers under /api/v1/events/:id/registration_site and /webhook_endpoints.
  class EventWebhooksController < BaseController
    skip_before_action :set_current_event_from_session
    # Audited by name below: the catch-all would file these under action
    # names the audit log doesn't have, and would copy an endpoint's secret.
    skip_after_action :log_admin_action
    before_action :set_event

    def update_site
      origins = params[:registration_site_origins].to_s.split(/[\s,]+/).reject(&:blank?)

      if @event.update(registration_site_origins: origins)
        audit(:record_update, @event, changed_fields: @event.previous_changes.slice("registration_site_origins"))
        redirect_to admin_event_api_access_path(@event), notice: "Registration site saved."
      else
        redirect_to admin_event_api_access_path(@event), alert: @event.errors.full_messages.to_sentence
      end
    end

    def create
      endpoint = @event.webhook_endpoints.new(
        url: params[:url].to_s.strip, description: params[:description].to_s.strip.presence, user: current_user
      )

      if endpoint.save
        audit(:record_create, endpoint, changed_fields: { "url" => [ nil, endpoint.url ] })
        flash[:webhook_secret] = endpoint.secret
        redirect_to admin_event_api_access_path(@event),
          notice: "Webhook endpoint added. Copy its signing secret now — it won't be shown again."
      else
        redirect_to admin_event_api_access_path(@event), alert: endpoint.errors.full_messages.to_sentence
      end
    end

    def test
      Webhooks::TestEvent.deliver_later(endpoint)
      redirect_to admin_event_api_access_path(@event), notice: "Test delivery queued. It will show below in a moment."
    end

    def enable
      endpoint.enable!
      audit(:record_update, endpoint, changed_fields: { "enabled" => [ false, true ] })
      redirect_to admin_event_api_access_path(@event), notice: "Webhook endpoint switched back on."
    end

    def destroy
      endpoint.destroy!
      audit(:record_destroy, endpoint, changed_fields: { "url" => [ endpoint.url, nil ] })
      redirect_to admin_event_api_access_path(@event), notice: "Webhook endpoint removed."
    end

    private

    def set_event
      @event = Event.find_by!(slug: params[:slug])
      authorize @event, :manage_api_tokens?
    end

    def audit(action, record, changed_fields:)
      AuditLog.log!(action: action, record: record, actor: current_user, event: @event,
        changed_fields: changed_fields, metadata: admin_audit_metadata.except(:params))
    end

    def endpoint
      @endpoint ||= @event.webhook_endpoints.find(params[:id])
    end
  end
end
