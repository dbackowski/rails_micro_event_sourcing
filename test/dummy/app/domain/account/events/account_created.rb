class Account
  module Events
    class AccountCreated < RailsMicroEventSourcing::Event
      aggregate_class Account
      event_attributes :name

      validates :name, presence: true
      validates :aggregate_id, absence: true, on: :create
    end
  end
end
