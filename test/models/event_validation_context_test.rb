# frozen_string_literal: true

require 'test_helper'

module RailsMicroEventSourcing
  # `save(context: :import)` replaces the :create validation context rather than
  # adding to it. The aggregate check used to be declared `on: :create`, so it
  # was skipped, and the write then saved the aggregate with `validate: false`
  # on the strength of a check that never ran: an invalid record was stored and
  # `save` returned true.
  class EventValidationContextTest < ActiveSupport::TestCase
    class StrictCustomer < Customer
      validates :last_name, exclusion: { in: ['Invalid'] }
    end

    class StrictCustomerUpdated < RailsMicroEventSourcing::Event
      aggregate_class StrictCustomer
      event_attributes :last_name
    end

    def setup
      @customer = Customer.create!(first_name: 'Jane', last_name: 'Doe', email: 'jane@example.com')
    end

    test 'an invalid aggregate is rejected in a custom context' do
      event = StrictCustomerUpdated.new(aggregate_id: @customer.id, last_name: 'Invalid')

      assert_no_difference 'RailsMicroEventSourcing::Event.count' do
        assert_not event.save(context: :import)
      end
      assert_includes event.errors[:last_name], 'is reserved'
      assert_equal 'Doe', @customer.reload.last_name
    end

    test 'a missing aggregate is a validation error in a custom context' do
      event = StrictCustomerUpdated.new(aggregate_id: 0, last_name: 'Roe')

      assert_not event.save(context: :import)
      assert_includes event.errors[:aggregate_id], 'does not reference an existing record'
    end

    test 'a valid event is saved in a custom context' do
      event = StrictCustomerUpdated.new(aggregate_id: @customer.id, last_name: 'Roe')

      assert event.save(context: :import)
      assert_equal 'Roe', @customer.reload.last_name
    end

    test 'a payload edited between two custom-context validations is checked again' do
      event = StrictCustomerUpdated.new(aggregate_id: @customer.id, last_name: 'Roe')
      assert event.valid?(:import)

      event.last_name = 'Invalid'

      assert_not event.valid?(:import)
    end

    test 'a persisted event does not validate its aggregate again' do
      event = StrictCustomerUpdated.create!(aggregate_id: @customer.id, last_name: 'Roe')
      @customer.update_column(:last_name, 'Invalid') # rubocop:disable Rails/SkipsModelValidations

      assert event.valid?(:import)
    end
  end
end
