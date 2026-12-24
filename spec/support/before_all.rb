# before_all { ... } builds records once for a whole example group instead of
# once per example, for groups whose examples all read the same expensive
# set-up. Plain before(:all) would commit those rows and leak them into every
# other spec; this opens a transaction around the group and rolls it back at
# the end. Each example still runs in its own (nested) transaction, so what an
# example writes is undone before the next one.
#
# Only the database is rewound. Ruby objects are not: a record held in an
# instance variable is the same object in every example, changes and all. So
# keep ids, and load the record where it is used:
#
#   before_all { @event_id = create(:event).id }
#   let(:event) { Event.find(@event_id) }
#
# `let` is not available inside the block (RSpec forbids it in before(:all)).
# Not for groups that turn transactional tests off.
module BeforeAll
  def before_all(&block)
    before(:all) do
      BeforeAll.pools.each { |pool| pool.pin_connection!(true) }
      instance_exec(&block)
    end

    after(:all) do
      BeforeAll.pools.each(&:unpin_connection!)
    end
  end

  # Pinning is how transactional tests themselves hold one connection in an
  # open transaction; pins nest, so each example's own becomes a savepoint
  # inside this one.
  def self.pools
    ActiveRecord::Base.connection_handler.connection_pool_list(:writing)
  end
end

RSpec.configure do |config|
  config.extend BeforeAll
end
