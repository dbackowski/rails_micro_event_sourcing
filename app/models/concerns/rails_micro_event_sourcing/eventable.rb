# frozen_string_literal: true

module RailsMicroEventSourcing
  module Eventable
    extend ActiveSupport::Concern

    included do
      class_attribute :enforce_events_only, instance_accessor: false, default: false

      # No `dependent:` on purpose. The log is append-only, so destroying an
      # aggregate must not touch its events: they keep the id they were written
      # with, and the events table can be granted INSERT/SELECT only.
      has_many :events, -> { order(:created_at, :id) }, # rubocop:disable Rails/HasManyOrHasOneDependent
               class_name: 'RailsMicroEventSourcing::Event',
               as: :eventable, inverse_of: :eventable
    end

    class_methods do
      def enforce_events_only!
        self.enforce_events_only = true
      end
    end

    # The write guard: once enforce_events_only! is declared, the record is
    # read-only unless an event (or a data repair) opens write access on it.
    def readonly?
      return super unless self.class.enforce_events_only?

      super || !@write_access
    end

    def enable_write_access!
      @write_access = true
    end

    def disable_write_access!
      @write_access = false
    end
  end
end
