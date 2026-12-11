# frozen_string_literal: true

require 'test_helper'

module RailsMicroEventSourcing
  # An event finds its aggregate through the model's default_scope, so a row the
  # scope hides reads as missing. That is deliberate: the same lookup is what
  # stops a tenant-scoped model (`default_scope { where(account_id: …) }`) from
  # being updated across tenants by a forged aggregate_id, and the gem can't tell
  # a tenant scope from a soft-delete one. A soft-deleted record is reached by
  # wrapping the event in `Model.unscoped { … }`, as the README documents — if
  # that stopped working, a restore event would have no route but
  # enable_write_access!, which leaves no event.
  class AggregateDefaultScopeTest < ActiveSupport::TestCase
    # last_name 'Deleted' stands in for a deleted_at column.
    class KeptCustomer < Customer
      default_scope { where.not(last_name: 'Deleted') }
    end

    class KeptCustomerRenamed < RailsMicroEventSourcing::Event
      aggregate_class KeptCustomer
      event_attributes :last_name
      validates :aggregate_id, presence: true
    end

    def setup
      @customer = Customer::Events::CustomerCreated.create!(
        first_name: 'Jane', last_name: 'Deleted', email: 'jane@example.com'
      ).aggregate
    end

    test 'a row hidden by the default_scope is not a valid aggregate_id' do
      event = KeptCustomerRenamed.new(aggregate_id: @customer.id, last_name: 'Doe')

      assert_not event.save
      assert_includes event.errors[:aggregate_id], 'does not reference an existing record'
      assert_equal 'Deleted', @customer.reload.last_name
    end

    test 'an event inside Model.unscoped reaches the hidden row' do
      event = KeptCustomer.unscoped do
        KeptCustomerRenamed.create!(aggregate_id: @customer.id, last_name: 'Doe')
      end

      assert_equal 'Doe', @customer.reload.last_name
      assert_equal @customer.id, event.aggregate.id
      assert_equal [event.id], @customer.events.where(type: KeptCustomerRenamed.name).pluck(:id)
    end
  end
end
