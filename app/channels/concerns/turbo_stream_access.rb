# Who may listen to a Turbo stream. Turbo itself only checks that Attend signed
# the stream's name, and a name doesn't expire or belong to anyone, so the
# policy decides here, on subscribing and again on each delivery. A name without
# a rule is refused: a page that subscribes to a new stream needs one added.
module TurboStreamAccess
  include RecheckedStreams

  def self.allowed?(user, stream_name)
    case stream_name
    when "user_#{user.id}_notifications"
      TicketPolicy.new(user, Ticket).index?
    when /\A[^:]+:messages\z/
      ticket = ticket_from(stream_name.delete_suffix(":messages"))
      ticket.present? && TicketPolicy.new(user, ticket).show?
    else
      false
    end
  end

  def self.ticket_from(gid_param)
    gid = GlobalID.parse(gid_param)
    Ticket.find_by(id: gid.model_id) if gid&.model_name == "Ticket"
  end
  private_class_method :ticket_from

  def subscribed
    stream_name = verified_stream_name_from_params
    return reject if stream_name.blank?

    stream_while_allowed(stream_name) { |user| TurboStreamAccess.allowed?(user, stream_name) }
  end
end
