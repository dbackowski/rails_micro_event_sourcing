# frozen_string_literal: true

require 'test_helper'

module RailsMicroEventSourcing
  # A transaction belongs to one connection. With the aggregate on another
  # (`connects_to` on its base class), each of its statements committed alone:
  # an event that failed left its change on the row with nothing in the log,
  # and the row lock ended with the read, so of two concurrent increments one
  # was lost. A single write in the happy path worked, so nothing showed it.
  class SeparateConnectionTest < ActiveSupport::TestCase
    # The same database through a pool of its own, which splits transactions
    # exactly as a second database does.
    class SeparateRecord < ActiveRecord::Base # rubocop:disable Rails/ApplicationRecord
      self.abstract_class = true
      establish_connection(ActiveRecord::Base.connection_db_config.configuration_hash)
    end

    class SeparateCustomer < SeparateRecord
      self.table_name = 'customers'
      include RailsMicroEventSourcing::Eventable
    end

    class SeparateCustomerCreated < RailsMicroEventSourcing::Event
      aggregate_class SeparateCustomer
      event_attributes :first_name, :last_name, :email
    end

    class SeparateCustomerSeen < RailsMicroEventSourcing::Event
    end

    ATTRIBUTES = { first_name: 'Jane', last_name: 'Doe', email: 'jane@example.com' }.freeze

    test 'a create event raises and writes nothing' do
      assert_rejected { SeparateCustomerCreated.create!(ATTRIBUTES) }
    end

    test 'an update event raises and leaves the record unchanged' do
      customer = SeparateCustomer.create!(ATTRIBUTES)

      assert_rejected { SeparateCustomerCreated.create!(aggregate_id: customer.id, first_name: 'Renamed') }
      assert_equal 'Jane', customer.reload.first_name
    end

    test 'a save that skips validation raises too' do
      assert_rejected { SeparateCustomerCreated.new(ATTRIBUTES).save(validate: false) }
    end

    test 'backfill! raises and writes nothing' do
      customer = SeparateCustomer.create!(ATTRIBUTES)

      assert_rejected { SeparateCustomerCreated.backfill!(customer) }
    end

    # A fact writes one row and locks nothing, so there is nothing to split.
    test 'a fact linked with eventable: is still recorded' do
      customer = SeparateCustomer.create!(ATTRIBUTES)

      event = SeparateCustomerSeen.create!(eventable: customer)

      assert_equal [event], customer.events.to_a
    end

    private

    def assert_rejected(&)
      assert_no_difference ['SeparateCustomer.count', 'RailsMicroEventSourcing::Event.count'] do
        error = assert_raises(ArgumentError, &)
        assert_match(/different database connections/, error.message)
      end
    end
  end
end
