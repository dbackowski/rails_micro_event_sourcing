# frozen_string_literal: true

require 'test_helper'

module RailsMicroEventSourcing
  # `event_attributes` defines methods on the event class, and used to accept a
  # name the event already relies on. `:id` made `event.id` return the payload
  # value, so a job or lookup given it found no event or another one; `:errors`
  # replaced the errors object with a payload string. Nothing raised. Such a
  # name must fail when the class is declared, not in stored data.
  class ReservedAttributeNamesTest < ActiveSupport::TestCase
    # The event depends on these too, but Rails' own check does not flag them.
    %i[id apply aggregate aggregate_id eventable].each do |name|
      test "declaring #{name} raises" do
        assert_reserved name
      end
    end

    # Methods of ActiveRecord::Base.
    %i[errors save attributes changes transaction].each do |name|
      test "declaring #{name}, an ActiveRecord method, raises" do
        assert_reserved name
      end
    end

    test 'a name given as a string is checked too' do
      assert_reserved 'id'
    end

    test 'the error names the event class and the attribute' do
      error = assert_raises(ArgumentError) { declare(:email, :id) }

      assert_match(/ReservedNameEvent/, error.message)
      assert_match(/event_attributes :id/, error.message)
    end

    test 'ordinary names and column names are still accepted' do
      names = %i[name email status amount metadata payload type created_at eventable_id]

      assert_equal names.map(&:to_s), declare(*names).event_attribute_names
    end

    private

    def assert_reserved(name)
      assert_raises(ArgumentError) { declare(name) }
    end

    def declare(*names)
      Class.new(Event) do
        def self.name = 'ReservedNameEvent'
        event_attributes(*names)
      end
    end
  end
end
