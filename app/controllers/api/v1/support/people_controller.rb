module Api
  module V1
    module Support
      # Global-admin only. Lets the support desk show who a ticket is from and
      # about, next to the ticket.
      class PeopleController < BaseController
        requires_scope "support:people"
        before_action -> { require_global_admin!("Only global admins can look up people") }

        # A POST although it only reads: email addresses in a query string end
        # up in access logs, here and at everything in between.
        def search
          identifiers = params.permit(emails: [], slack_ids: [], registration_ids: []).to_h.symbolize_keys
          summaries = ::Support::FindPeople.call(**identifiers).map do |match|
            ::Support::PersonSummary.new(match.person, matched_by: match.matched_by)
          end
          log_views(summaries)

          render json: { people: summaries.map(&:as_json) }
        end

        private

        # One entry for everyone whose details go out, so that the guardians on
        # a participant's card, for one, have it in their history as well.
        def log_views(summaries)
          found = summaries.map(&:person)

          summaries.flat_map(&:people).uniq.each do |person|
            AuditLog.log_view_later(record: person, actor: current_user, metadata: {
              what: "support_people",
              source: "api",
              shown_with_another: (true unless found.include?(person)),
              global_api_token_id: (current_token.id if current_token.is_a?(GlobalApiToken)),
              reference: params[:reference].to_s.first(50).presence,
              ip: request.remote_ip
            }.compact)
          end
        end
      end
    end
  end
end
