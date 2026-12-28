# Whether the people working an event hold the training their place requires.
# Badges name the roles that need them (TrainingBadge#required_roles); this
# matches those against each person's roles and their current awards, in a
# fixed number of queries however long the roster is.
#
#   status = TrainingStatus.for_event(event)
#   status.for(user).state  # => :trained, :expiring, :untrained or :not_required
class TrainingStatus
  Result = Data.define(:required, :missing, :lapsed, :expiring, :awards, :ineligible, :unconfirmed) do
    def initialize(unconfirmed: false, **) = super

    # Ineligible beats everything: a "yes" declaration the Hack Club Safety
    # Team hasn't cleared (TrainingDisclosure) means they can't work the
    # event, whatever badges they hold.
    def state
      if unconfirmed then :unconfirmed
      elsif ineligible then :ineligible
      elsif required.empty? then :not_required
      elsif missing.any? then :untrained
      elsif expiring.any? then :expiring
      else :trained
      end
    end

    def trained?
      %i[trained expiring not_required].include?(state)
    end

    # The award that covers a required badge, for its expiry date.
    def award_for(badge)
      awards.find { |award| award.training_badge_id == badge.id }
    end
  end

  NOT_REQUIRED = Result.new(required: [], missing: [], lapsed: [], expiring: [], awards: [], ineligible: false)
  UNCONFIRMED = NOT_REQUIRED.with(unconfirmed: true)

  # Staff by their event roles, volunteers as "volunteer", and the event's
  # series owners and organizers as "event_admin" — they act as event admins
  # on every event in the series without a role on each.
  #
  # Ineligibility comes from criminal-record declarations, so it's only for
  # people who manage the event's staff: with include_ineligible: false,
  # everyone shows their training state as if they'd been cleared.
  #
  # People who haven't confirmed they're working the event (AwaitsAcceptance)
  # show as :unconfirmed and nothing more, unless include_unconfirmed is set for
  # someone who may see them anyway.
  def self.for_event(event, include_ineligible: true, include_unconfirmed: false)
    roles = Hash.new { |hash, key| hash[key] = [] }
    event.event_role_assignments.pluck(:user_id, :role).each { |user_id, role| roles[user_id] << role }
    event.event_volunteers.pluck(:user_id).each { |user_id| roles[user_id] << "volunteer" }
    series_member_ids(event).each { |user_id| roles[user_id] |= [ "event_admin" ] }
    new(roles, include_ineligible: include_ineligible, unconfirmed_ids: include_unconfirmed ? [] : event.unconfirmed_worker_ids)
  end

  # For the person themselves: what they still have to do.
  def self.for_user_at_event(user, event, include_ineligible: false)
    roles = user.event_role_assignments.where(event: event).pluck(:role)
    roles << "volunteer" if event.event_volunteers.exists?(user: user)
    roles |= [ "event_admin" ] if user.series_member_for_event?(event)
    new({ user.id => roles }, include_ineligible: include_ineligible).for(user)
  end

  def self.series_member_ids(event)
    return [] if event.event_series_id.blank?

    SeriesRoleAssignment.where(event_series_id: event.event_series_id).pluck(:user_id)
  end

  # roles_by_user_id: { user_id => [role, ...] }
  def initialize(roles_by_user_id, now: Time.current, include_ineligible: true, unconfirmed_ids: [])
    @unconfirmed_ids = unconfirmed_ids
    @roles_by_user_id = roles_by_user_id
    @now = now
    @include_ineligible = include_ineligible
  end

  def for(user)
    results[user.is_a?(User) ? user.id : user] || NOT_REQUIRED
  end

  def summary
    states = results.values.map(&:state)
    {
      required: states.count { |state| !state.in?(%i[not_required unconfirmed]) },
      untrained: states.count(:untrained),
      expiring: states.count(:expiring),
      ineligible: states.count(:ineligible)
    }
  end

  private

  def results
    @results ||= begin
      all_roles = @roles_by_user_id.values.flatten.uniq
      badges = all_roles.empty? ? [] : TrainingBadge.required_of_any(all_roles).ordered.to_a
      awards = badges.empty? ? [] : TrainingBadgeAward.unrevoked.includes(:badge)
        .where(user_id: @roles_by_user_id.keys, training_badge_id: badges.map(&:id))
        .order(:expires_at).to_a
      awards_by_user = awards.group_by(&:user_id)
      ineligible_ids = @include_ineligible ? TrainingDisclosure.ineligible_user_ids(@roles_by_user_id.keys) : []

      @roles_by_user_id.to_h do |user_id, roles|
        next [ user_id, UNCONFIRMED ] if @unconfirmed_ids.include?(user_id)

        required = badges.select { |badge| badge.required_for?(roles) }
        held = awards_by_user.fetch(user_id, [])
        current = required.filter_map { |badge| best_award(held, badge) { |award| award.current?(@now) } }
        missing = required.reject { |badge| current.any? { |award| award.training_badge_id == badge.id } }
        lapsed = missing.select { |badge| held.any? { |award| award.training_badge_id == badge.id } }
        expiring = required.select { |badge| current.any? { |award| award.training_badge_id == badge.id && award.expiring_soon?(@now) } }

        [ user_id, Result.new(required: required, missing: missing, lapsed: lapsed, expiring: expiring, awards: current,
          ineligible: ineligible_ids.include?(user_id)) ]
      end
    end
  end

  # The longest-lasting current award for a badge: a never-expiring one beats
  # any dated one.
  def best_award(held, badge)
    held.select { |award| award.training_badge_id == badge.id && yield(award) }
      .max_by { |award| award.expires_at || Time.zone.local(9999) }
  end
end
