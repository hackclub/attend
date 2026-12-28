class ImpersonationsController < ApplicationController
  def destroy
    impersonated_user_id = current_user&.id

    if impersonator&.global_admin?
      Rails.logger.info("[Security] Impersonation ended: admin=#{impersonator.id} target=#{impersonated_user_id} ip=#{request.remote_ip}")

      return_to_impersonator
      redirect_to admin_users_path, notice: "You have stopped impersonating."
    else
      redirect_to root_path, alert: "Could not restore your session."
    end
  end
end
