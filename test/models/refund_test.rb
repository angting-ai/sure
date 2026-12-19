require "test_helper"

class RefundTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:dylan_family)
    @checking = accounts(:depository)
    @card = accounts(:credit_card)
    @clothing = @family.categories.create!(name: "Clothing")

    @purchase = create_transaction(account: @card, amount: 200, date: Date.new(2026, 11, 3), name: "Zalando", category: @clothing).transaction
  end

  test "links a refund to its purchase and gives it the purchase's category" do
    refund = refund_entry(80).transaction

    link = Refund.link!(refund: refund, purchase: @purchase)

    assert link.confirmed?
    assert refund.reload.refund?
    assert @purchase.reload.refunded?
    assert_equal @clothing, refund.category
  end

  test "replaces a category the user locked on the refund, since a linked refund takes its purchase's" do
    returns = @family.categories.create!(name: "Returns")
    refund = refund_entry(80).transaction
    refund.update!(category: returns)
    refund.lock_attr!(:category_id)

    Refund.link!(refund: refund, purchase: @purchase)

    assert_equal @purchase.category, refund.reload.category
    assert refund.category_set_on_refunded_purchase?
    assert_not refund.category_editable?
  end

  test "a linked refund follows its purchase's category, and is editable again once unlinked" do
    refund = refund_entry(80).transaction
    link = Refund.link!(refund: refund, purchase: @purchase)
    home = @family.categories.create!(name: "Home")

    @purchase.update!(category: home)
    assert_equal home, refund.reload.category

    @purchase.update!(category: nil)
    assert_nil refund.reload.category

    link.destroy!
    refund.reload
    assert_not refund.category_set_on_refunded_purchase?
    assert refund.category_editable?
  end

  test "a linked refund is never uncategorized" do
    @purchase.update!(category: nil)
    refund = refund_entry(80)
    Refund.link!(refund: refund.transaction, purchase: @purchase)

    assert_not_includes Entry.uncategorized_transactions, refund
    search = Transaction::Search.new(@family, filters: { categories: [ Category::UNCATEGORIZED_FILTER_VALUE ] })
    assert_not_includes search.transactions_scope, refund.transaction
    assert_includes search.transactions_scope, @purchase
  end

  test "a purchase takes several partial refunds and reports its net cost" do
    Refund.link!(refund: refund_entry(80).transaction, purchase: @purchase)
    Refund.link!(refund: refund_entry(45, date: Date.new(2026, 12, 12)).transaction, purchase: @purchase)

    @purchase.reload
    assert_equal Money.new(125, "USD"), @purchase.refunded_amount
    assert_equal Money.new(75, "USD"), @purchase.net_cost
  end

  test "refunds can't add up to more than the purchase" do
    Refund.link!(refund: refund_entry(150).transaction, purchase: @purchase)

    link = Refund.new(inflow_transaction: refund_entry(60).transaction, outflow_transaction: @purchase.reload, status: "confirmed")

    assert_not link.valid?
    assert_includes link.errors[:base], "Only $50.00 of this purchase is left to refund"
  end

  test "pending suggestions on the purchase leave its refundable amount alone" do
    Refund.create!(inflow_transaction: refund_entry(150).transaction, outflow_transaction: @purchase, status: "pending")

    assert Refund.new(inflow_transaction: refund_entry(200).transaction, outflow_transaction: @purchase.reload, status: "confirmed").valid?
  end

  test "a refund can't be dated before its purchase" do
    link = Refund.new(inflow_transaction: refund_entry(80, date: Date.new(2026, 11, 1)).transaction, outflow_transaction: @purchase, status: "confirmed")

    assert_not link.valid?
    assert_includes link.errors[:base], "A refund can't be dated before its purchase"
  end

  test "the refund must be money coming in and the purchase money going out" do
    link = Refund.new(inflow_transaction: @purchase, outflow_transaction: refund_entry(80).transaction)

    assert_not link.valid?
    assert link.errors.of_kind?(:inflow_transaction, :not_an_inflow)
    assert link.errors.of_kind?(:outflow_transaction, :not_an_outflow)
  end

  test "a transfer leg, a split purchase, a pending or an excluded purchase can't be linked" do
    transfer_out = transactions(:transfer_out)
    split = create_transaction(account: @card, amount: 100, date: Date.new(2026, 11, 3))
    split.split!([ { name: "Shirt", amount: 60 }, { name: "Socks", amount: 40 } ])
    pending = create_transaction(account: @card, amount: 100, date: Date.new(2026, 11, 3))
    pending.transaction.update!(extra: { "plaid" => { "pending" => true } })
    excluded = create_transaction(account: @card, amount: 100, date: Date.new(2026, 11, 3), excluded: true)

    {
      transfer: transfer_out, split_parent: split.reload.transaction,
      pending: pending.transaction, excluded: excluded.transaction
    }.each do |reason, purchase|
      link = Refund.new(inflow_transaction: refund_entry(10, date: Date.new(2026, 12, 31)).transaction, outflow_transaction: purchase)

      assert_not link.valid?, "#{reason} purchase should not be linkable"
      assert link.errors.of_kind?(:outflow_transaction, reason), "expected #{reason}, got #{link.errors.details}"
    end
  end

  test "a part of a split purchase can be linked" do
    split = create_transaction(account: @card, amount: 100, date: Date.new(2026, 11, 3))
    shirt, = split.split!([ { name: "Shirt", amount: 60 }, { name: "Socks", amount: 40 } ])

    assert Refund.link!(refund: refund_entry(60).transaction, purchase: shirt.transaction).persisted?
  end

  test "the refund and the purchase must belong to one family" do
    other_family = families(:empty)
    other_account = other_family.accounts.create!(name: "Elsewhere", balance: 0, currency: "USD", accountable: Depository.new)

    link = Refund.new(inflow_transaction: refund_entry(80, account: other_account).transaction, outflow_transaction: @purchase)

    assert_not link.valid?
    assert_includes link.errors[:base], "The refund and the purchase must belong to the same family"
  end

  test "a refund in another currency counts at the rate on the refund's date" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.new(2026, 12, 3), rate: 1.1)

    link = Refund.link!(refund: refund_entry(100, currency: "EUR").transaction, purchase: @purchase)

    assert_not link.cap_unverified?
    assert_equal Money.new(110, "USD"), @purchase.reload.refunded_amount
  end

  test "a missing exchange rate allows the link but leaves the amounts unknown" do
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)

    link = Refund.link!(refund: refund_entry(100, currency: "EUR").transaction, purchase: @purchase)

    assert link.cap_unverified?
    assert_nil @purchase.reload.refunded_amount
    assert_nil @purchase.net_cost
  end

  test "deleting either side removes the link and the other side stands alone" do
    refund = refund_entry(80).transaction
    Refund.link!(refund: refund, purchase: @purchase)

    assert_difference "Refund.count", -1 do
      @purchase.entry.destroy!
    end
    assert_not refund.reload.refund?

    other = refund_entry(80).transaction
    purchase = create_transaction(account: @card, amount: 90, date: Date.new(2026, 11, 3)).transaction
    Refund.link!(refund: other, purchase: purchase)

    assert_difference "Refund.count", -1 do
      other.entry.destroy!
    end
    assert_not purchase.reload.refunded?
  end

  test "confirming a suggestion checks the rules again and copies the category" do
    refund = refund_entry(80).transaction
    link = Refund.create!(inflow_transaction: refund, outflow_transaction: @purchase, status: "pending")
    assert_nil refund.reload.category

    link.confirm!

    assert link.reload.confirmed?
    assert_equal @clothing, refund.reload.category
  end

  test "confirming fails when the purchase can no longer be linked" do
    link = Refund.create!(inflow_transaction: refund_entry(80).transaction, outflow_transaction: @purchase, status: "pending")
    @purchase.entry.update!(excluded: true)

    assert_raises(ActiveRecord::RecordInvalid) { link.reload.confirm! }
    assert link.reload.pending?
  end

  test "rejecting a suggestion remembers the pair" do
    refund = refund_entry(80).transaction
    link = Refund.create!(inflow_transaction: refund, outflow_transaction: @purchase, status: "pending")

    assert_difference [ "Refund.count" ], -1 do
      assert_difference "RejectedRefund.count", 1 do
        link.reject!
      end
    end
    assert RejectedRefund.exists?(inflow_transaction_id: refund.id, outflow_transaction_id: @purchase.id)
  end

  test "linking and unlinking move the family's entries cache version" do
    refund = refund_entry(80).transaction

    assert_changes -> { @family.reload.entries_cache_version } do
      travel 1.second do
        @link = Refund.link!(refund: refund, purchase: @purchase)
      end
    end

    assert_changes -> { @family.reload.entries_cache_version } do
      travel 2.seconds do
        @link.destroy!
      end
    end
  end

  test "a sync that changes the amount or date keeps the link" do
    refund = refund_entry(80).transaction
    link = Refund.link!(refund: refund, purchase: @purchase)

    @purchase.entry.update!(amount: 50, date: Date.new(2026, 12, 20))

    assert Refund.exists?(link.id)
    assert_equal Money.new(0, "USD"), @purchase.reload.net_cost
  end

  test "a sign flip on either side removes the link and logs why" do
    refund = refund_entry(80).transaction
    Refund.link!(refund: refund, purchase: @purchase)

    assert_difference -> { Refund.count } => -1, -> { DebugLogEntry.where(category: "refunds").count } => 1 do
      refund.entry.update!(amount: 80)
    end

    other = refund_entry(30).transaction
    Refund.link!(refund: other, purchase: @purchase.reload)

    assert_difference "Refund.count", -1 do
      @purchase.entry.update!(amount: -200)
    end
  end

  test "a side that becomes a transfer leg loses its link" do
    refund = refund_entry(80).transaction
    Refund.link!(refund: refund, purchase: @purchase)

    assert_difference "Refund.count", -1 do
      @purchase.update!(kind: "cc_payment")
    end
    assert_equal "became_transfer", DebugLogEntry.where(category: "refunds").last.metadata["reason"]
  end

  test "a linked transaction can't be split" do
    refund = refund_entry(80).transaction
    Refund.link!(refund: refund, purchase: @purchase)

    assert_not @purchase.reload.splittable?
    assert_not refund.reload.splittable?
    assert_equal "Transaction is linked to a refund", @purchase.not_splittable_reason
  end

  private
    def refund_entry(amount, date: Date.new(2026, 12, 3), account: @checking, currency: "USD")
      create_transaction(account: account, amount: -amount, date: date, currency: currency, name: "Zalando refund")
    end
end
