class Customer
  module Events
    class CustomerCreated < RailsMicroEventSourcing::Event
      aggregate_class Customer
      event_attributes :first_name, :last_name, :email

      validates :first_name, presence: true
      validates :last_name, presence: true
      validates :email, presence: true

      # A present aggregate_id would load and overwrite an existing record.
      validates :aggregate_id, absence: true, on: :create
    end
  end
end
