# frozen_string_literal: true

require 'test_helper'

module RailsMicroEventSourcing
  # eventable_id is a bigint unless the host changes it, and Rails casts a UUID
  # into it with to_i: '550e8400-…' became 550, 'aaaaaaaa-…' became 0. The
  # aggregate was saved correctly while its event pointed nowhere, or at the
  # same number as another record's — current UUIDv7 ids all became 1, so every
  # record of the model shared one history. Nothing raised, and the log cannot
  # be repaired afterwards.
  class UuidAggregateTest < ActiveSupport::TestCase
    class Widget < ::ApplicationRecord
      self.table_name = 'uuid_widgets'
      include RailsMicroEventSourcing::Eventable
    end

    class WidgetCreated < RailsMicroEventSourcing::Event
      aggregate_class Widget
      event_attributes :uuid, :name

      def apply(widget)
        widget.id = uuid
        widget.name = name
      end
    end

    class WidgetRenamed < RailsMicroEventSourcing::Event
      aggregate_class Widget
      event_attributes :name
      validates :aggregate_id, presence: true
    end

    class WidgetSeen < RailsMicroEventSourcing::Event
    end

    DIGITS_FIRST = '550e8400-e29b-41d4-a716-446655440000'
    SAME_DIGITS = '550f8400-e29b-41d4-a716-446655440000'
    LETTERS_FIRST = 'aaaaaaaa-e29b-41d4-a716-446655440000'

    def setup
      Event.connection.create_table(:uuid_widgets, id: :uuid) { |t| t.string :name }
      Widget.reset_column_information
    end

    # The column changes are undone by the transaction, after `teardown` ran;
    # only then can the cached schema and prepared statements be dropped.
    def after_teardown
      super
      forget_events_schema
    end

    test 'a create event raises and writes neither the aggregate nor the event' do
      [DIGITS_FIRST, LETTERS_FIRST].each do |id|
        assert_no_difference ['Widget.count', 'Event.count'] do
          assert_key_rejected { WidgetCreated.create!(uuid: id, name: 'New') }
        end
      end
    end

    test 'an update event raises and leaves the aggregate unchanged' do
      widget = Widget.create!(id: DIGITS_FIRST, name: 'Old')

      assert_no_difference 'Event.count' do
        assert_key_rejected { WidgetRenamed.create!(aggregate_id: widget.id, name: 'New') }
      end
      assert_equal 'Old', widget.reload.name
    end

    test 'a save that skips validation is rejected too' do
      assert_key_rejected { WidgetCreated.new(uuid: DIGITS_FIRST, name: 'New').save(validate: false) }
    end

    test 'a fact linked with eventable: or built through events raises' do
      widget = Widget.create!(id: LETTERS_FIRST, name: 'Seen')

      assert_no_difference 'Event.count' do
        assert_key_rejected { WidgetSeen.create!(eventable: widget) }
        assert_key_rejected { widget.events.create!(type: WidgetSeen.name) }
      end
    end

    # The guard compares with the linked record, so it must not judge an id
    # reassigned after linking by the record it replaced.
    test 'a fact whose eventable_id is reassigned after linking is still written' do
      first, second = %w[a b].map { |n| Customer.create!(first_name: n, last_name: n, email: "#{n}@example.com") }
      event = WidgetSeen.new(eventable: first)
      event.eventable_id = second.id
      event.save!

      assert_equal [event], second.events.to_a
    end

    # With the key cut to 550, the existence check found the other record's
    # event and backfill! returned nil, as if the history were already there.
    test 'backfill! raises, even when a truncated key would match existing history' do
      widget = Widget.create!(id: DIGITS_FIRST, name: 'Old')
      WidgetSeen.create!(eventable_type: Widget.polymorphic_name, eventable_id: 550)

      assert_no_difference 'Event.count' do
        assert_key_rejected { WidgetCreated.backfill!(widget) }
      end
    end

    %i[uuid string].each do |type|
      test "with a #{type} eventable_id, each aggregate has its own history" do
        change_eventable_id(type)
        first, second = [DIGITS_FIRST, SAME_DIGITS].map { |id| WidgetCreated.create!(uuid: id, name: 'New').aggregate }
        WidgetRenamed.create!(aggregate_id: first.id, name: 'Renamed')
        WidgetSeen.create!(eventable: first)

        assert_equal [WidgetCreated, WidgetRenamed, WidgetSeen], first.events.map(&:class)
        assert_equal [WidgetCreated], second.events.map(&:class)
        assert_equal first, Event.find(first.events.first.id).aggregate
      end

      test "with a #{type} eventable_id, backfill! is idempotent per record" do
        change_eventable_id(type)
        widgets = [DIGITS_FIRST, SAME_DIGITS].map { |id| Widget.create!(id:, name: 'Old') }

        2.times { widgets.each { |widget| WidgetCreated.backfill!(widget) } }

        assert_equal([1, 1], widgets.map { |widget| widget.events.count })
      end
    end

    test 'with a string eventable_id, integer-keyed aggregates keep working' do
      old = Customer::Events::CustomerCreated.create!(first_name: 'A', last_name: 'B', email: 'a@example.com')
      change_eventable_id(:string)
      customer = Customer.find(old.aggregate.id)

      event = Customer::Events::CustomerUpdated.create!(aggregate_id: customer.id, first_name: 'C')

      assert_equal customer.id.to_s, event.aggregate_id
      assert_equal 2, customer.events.count
      assert_equal [customer] * 2, Customer.find(customer.id).events.includes(:eventable).map(&:aggregate)
      assert_nil Customer::Events::CustomerCreated.backfill!(customer)
    end

    private

    def assert_key_rejected(&)
      error = assert_raises(ArgumentError, &)
      assert_match(/does not fit .*eventable_id/, error.message)
    end

    # What the README tells a host to do: a uuid column from the start (nothing
    # to convert), or a string one converted in place.
    def change_eventable_id(type)
      using = type == :uuid ? 'NULL::uuid' : 'eventable_id::varchar'
      Event.connection.change_column(Event.table_name, :eventable_id, type, using:)
      forget_events_schema
    end

    def forget_events_schema
      Event.connection.clear_cache!
      Event.reset_column_information
      Event.descendants.each(&:reset_column_information)
    end
  end
end
