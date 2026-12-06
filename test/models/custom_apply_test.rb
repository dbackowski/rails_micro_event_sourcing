# frozen_string_literal: true

require 'test_helper'

module RailsMicroEventSourcing
  # The README's custom `apply` used to add the payload value as given:
  # `account.balance += amount`. Payload values are JSON, so a BigDecimal
  # arrives as "10.5" and a value from params stays a string, and both raised
  # TypeError. `apply` also runs before the event's own validations, so "abc"
  # raised too instead of failing `validates :amount, numericality:` — a 500
  # where `save` should have returned false. This pins the documented pattern.
  class CustomApplyTest < ActiveSupport::TestCase
    class Wallet < ::ApplicationRecord
      self.table_name = 'custom_apply_wallets'
      include RailsMicroEventSourcing::Eventable
    end

    # As in the README, with the cast it now shows.
    class WalletCredited < RailsMicroEventSourcing::Event
      aggregate_class Wallet
      event_attributes :amount
      validates :amount, numericality: { greater_than: 0 }

      def apply(wallet)
        wallet.balance += amount.to_d
      end
    end

    def setup
      Event.connection.create_table(:custom_apply_wallets) do |t|
        t.decimal :balance, precision: 12, scale: 2, default: 0, null: false
      end
      Wallet.reset_column_information
      @wallet = Wallet.create!
    end

    test 'a decimal amount reaches apply as a string' do
      assert_equal '10.5', WalletCredited.new(amount: BigDecimal('10.5')).amount
    end

    test 'numbers, decimals and strings from params are all added' do
      [10, 10.5, BigDecimal('10.5'), '10', '10.5'].each { |amount| credit!(amount) }

      assert_equal BigDecimal('51.5'), @wallet.reload.balance
    end

    test 'an invalid amount fails validation instead of raising in apply' do
      ['abc', '', nil, -1].each do |amount|
        event = WalletCredited.new(aggregate_id: @wallet.id, amount:)

        assert_not event.save, "#{amount.inspect} was saved"
        assert event.errors.include?(:amount), "#{amount.inspect}: #{event.errors.full_messages}"
      end
      assert_equal 0, @wallet.reload.balance
    end

    private

    def credit!(amount)
      WalletCredited.create!(aggregate_id: @wallet.id, amount:)
    end
  end
end
