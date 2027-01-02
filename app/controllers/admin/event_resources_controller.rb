module Admin
  class EventResourcesController < BaseController
    include DirectUploadedBlobs
    include ServesPrivateFiles

    before_action :authorize_event
    before_action :set_resource, except: [ :index, :create ]

    def index
      @record = EventResource.new
      load_resources
    end

    def create
      attributes = params.require(:event_resource).permit(:title, :file, :external_url)
      @record = current_event.event_resources.build(uploaded_files_only(attributes, :file))

      if @record.save
        redirect_to admin_event_files_path(current_event), notice: "Added to event files. Only staff can see it until you share it."
      else
        load_resources
        render :index, status: :unprocessable_content
      end
    end

    def show
      return head :not_found unless @record.file.attached?

      send_private_file(@record.file)
    end

    def share
      @record.update!(shared_at: Time.current)
      redirect_to admin_event_files_path(current_event), notice: "Shared with confirmed participants."
    end

    def unshare
      @record.update!(shared_at: nil)
      redirect_to admin_event_files_path(current_event), notice: "Removed from participant dashboards. The Attend link is now inactive."
    end

    def destroy
      @record.destroy!
      redirect_to admin_event_files_path(current_event), notice: "Removed from event files.", status: :see_other
    end

    private

    def authorize_event
      event = Event.find_by!(slug: params[:event_slug])
      authorize event, :manage_integrations?
      set_current_event(event)
    end

    def set_resource
      @record = current_event.event_resources.find(params[:id])
    end

    def load_resources
      @resources = current_event.event_resources.with_attached_file.order(created_at: :desc)
    end
  end
end
