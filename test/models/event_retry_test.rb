# frozen_string_literal: true

require 'test_helper'

module RailsMicroEventSourcing
  # A rollback makes the event a new record again, but Rails leaves its other
  # attributes as they were — including the `eventable` link the gem had just
  # set. The next save took that link for one passed by the caller and raised
  # "finds its Customer by aggregate_id", so retrying after a deadlock failed
  # and hid the deadlock behind an error about something nobody had done.
  class EventRetryTest < ActiveSupport::TestCase
    # Fails once, after the aggregate and the event were both written.
    module FailsOnce
      extend ActiveSupport::Concern

      included do
        attr_accessor :fail_once

        after_create do
          if fail_once
            self.fail_once = false
            raise ActiveRecord::Deadlocked, 'simulated'
          end
        end
      end
    end

    class FlakyCreated < Customer::Events::CustomerCreated
      include FailsOnce
    end

    class FlakyUpdated < Customer::Events::CustomerUpdated
      include FailsOnce
    end

    ATTRIBUTES = { first_name: 'Jane', last_name: 'Doe', email: 'jane@example.com' }.freeze

    test 'a create event can be saved again after its own save failed' do
      event = FlakyCreated.new(fail_once: true, **ATTRIBUTES)
      assert_raises(ActiveRecord::Deadlocked) { in_savepoint { event.save! } }

      assert_writes(event, customers: 1) { event.save! }
    end

    test 'an update event can be saved again after its own save failed' do
      customer = Customer.create!(ATTRIBUTES)
      event = FlakyUpdated.new(fail_once: true, aggregate_id: customer.id, first_name: 'Renamed')
      assert_raises(ActiveRecord::Deadlocked) { in_savepoint { event.save! } }
      assert_equal 'Jane', customer.reload.first_name

      assert_writes(event, customers: 0) { event.save! }
      assert_equal 'Renamed', customer.reload.first_name
    end

    test 'an event can be saved again after a later step rolled it back' do
      event = Customer::Events::CustomerCreated.new(ATTRIBUTES)
      in_savepoint do
        event.save!
        raise ActiveRecord::Rollback
      end

      assert_writes(event, customers: 1) { event.save! }
    end

    test 'the retry may skip validation' do
      event = FlakyCreated.new(fail_once: true, **ATTRIBUTES)
      assert_raises(ActiveRecord::Deadlocked) { in_savepoint { event.save! } }

      assert_writes(event, customers: 1) { event.save(validate: false) }
    end

    # Only the gem's own link is dropped; one the caller sets is still refused.
    test 'an eventable set by the caller before the retry still raises' do
      other = Customer.create!(first_name: 'Other', last_name: 'O', email: 'other@example.com')
      event = FlakyCreated.new(fail_once: true, **ATTRIBUTES)
      assert_raises(ActiveRecord::Deadlocked) { in_savepoint { event.save! } }

      event.eventable = other

      assert_raises(ArgumentError) { event.save! }
    end

    test 'a saved event keeps its link when saved or validated again' do
      event = Customer::Events::CustomerCreated.create!(ATTRIBUTES)
      customer = event.aggregate

      assert_raises(ActiveRecord::ReadOnlyRecord) { event.save! }
      assert event.valid?
      assert_same customer, event.aggregate
    end

    private

    # A savepoint of its own, so the rollback happens inside the test's transaction.
    def in_savepoint(&)
      Event.transaction(requires_new: true, &)
    end

    def assert_writes(event, customers:, &)
      assert_difference({ 'Customer.count' => customers, 'RailsMicroEventSourcing::Event.count' => 1 }, &)
      assert_equal event.aggregate, Event.find(event.id).aggregate
    end
  end
end
