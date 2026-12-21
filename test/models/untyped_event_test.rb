# frozen_string_literal: true

require 'test_helper'

module RailsMicroEventSourcing
  # Rails sets `type` only on subclasses, so the base Event — created directly,
  # or built through `customer.events` without `type:` — passed validation and
  # then hit the NOT NULL column with a bare PG::NotNullViolation that never
  # said what was wrong. It is always a programmer error, so it raises before
  # anything runs, and names the fix.
  class UntypedEventTest < ActiveSupport::TestCase
    setup do
      @customer = Customer::Events::CustomerCreated.create!(
        first_name: 'Jane', last_name: 'Doe', email: 'jane@example.com'
      ).aggregate
    end

    test 'creating the base class raises ArgumentError and writes nothing' do
      assert_no_difference 'Event.count' do
        error = assert_raises(ArgumentError) { Event.create!(payload: { note: 'hi' }) }
        assert_match(/create a subclass/, error.message)
      end
    end

    test 'save raises rather than returning false' do
      assert_raises(ArgumentError) { Event.new(payload: { note: 'hi' }).save }
    end

    test 'building through events without type: raises' do
      assert_no_difference 'Event.count' do
        assert_raises(ArgumentError) { @customer.events.create!(payload: { note: 'hi' }) }
      end
    end

    test 'building through events with type: still works' do
      event = @customer.events.create!(type: Customer::Events::CustomerLoginFailed.name, email: 'jane@example.com')

      assert_predicate event, :persisted?
    end
  end
end
