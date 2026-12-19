# frozen_string_literal: true

require 'test_helper'

module RailsMicroEventSourcing
  # The mirror of MissingAggregateIdTest. Create or update is decided by
  # aggregate_id alone, so a creation event handed one — a permit list shared
  # with the update action, an import row, a hand-written "record the creation"
  # call — loaded that record and overwrote it, and the log gained a second
  # "created" event for it, with save returning true. Creation events declare
  # `validates :aggregate_id, absence: true, on: :create` (README, Updates); this
  # guards that the declaration turns it into a normal validation failure with
  # nothing written. `on: :create` matters: once saved, aggregate_id mirrors the
  # created record's id, so without it a saved creation event reads as invalid.
  class UnexpectedAggregateIdTest < ActiveSupport::TestCase
    setup do
      @customer = Customer::Events::CustomerCreated.create!(
        first_name: 'Jane', last_name: 'Doe', email: 'jane@example.com'
      ).aggregate
    end

    test 'a creation event with an aggregate_id is invalid and leaves the record untouched' do
      event = Customer::Events::CustomerCreated.new(
        aggregate_id: @customer.id, first_name: 'Mallory', last_name: 'Doe', email: 'jane@example.com'
      )

      assert_no_difference ['Customer.count', 'RailsMicroEventSourcing::Event.count'] do
        assert_not event.save
      end
      assert_includes event.errors[:aggregate_id], 'must be blank'
      assert_equal 'Jane', @customer.reload.first_name
      assert_equal 1, @customer.events.count
    end

    test 'a saved creation event stays valid' do
      assert_predicate @customer.events.first, :valid?
    end
  end
end
