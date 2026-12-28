# Where Slack sends someone who opened an incident report's Work Object
# before Attend could match their Slack account to an Attend account.
#
# This page only checks and explains. It never links the Slack ID in the
# token to whoever is signed in: the token can be forwarded, and linking on
# it would let a Slack user borrow the access of whichever admin opened their
# link. The only link that counts is the Slack ID Hack Club Auth reports for
# the account (users.verified_slack_id), refreshed at every sign-in.
class SlackLinksController < ApplicationController
  before_action :require_sign_in

  def show
    @slack_user_id = SlackWorkObjects::Viewer.slack_user_id_from_link_token(params[:token])
    @state = link_state
  end

  private

  def require_sign_in
    return if user_signed_in?

    store_location_for(:user, request.fullpath)
    render :sign_in, status: :unauthorized
  end

  def link_state
    return :invalid if @slack_user_id.blank?
    return :no_slack if current_user.verified_slack_id.blank?
    return :different if current_user.verified_slack_id != @slack_user_id
    return :duplicate unless SlackWorkObjects::Viewer.new(@slack_user_id).linked?

    current_user.global_admin? ? :linked : :no_access
  end
end
