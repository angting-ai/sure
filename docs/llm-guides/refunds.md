# Refunds

A [Refund](../../app/models/refund.rb) links an incoming transaction (the
refund, `inflow_transaction`) to the earlier purchase it gives money back for
(`outflow_transaction`). It sits beside [Transfer](../../app/models/transfer.rb)
and follows the same shape: a join row between two transactions, a `pending` or
`confirmed` status, and a [RejectedRefund](../../app/models/rejected_refund.rb)
for suggestions the user turned down. The transaction side lives in
[Transaction::Refundable](../../app/models/transaction/refundable.rb).

## Rules

- A refund always has a purchase. There is no refund kind and no unlinked
  refund: an incoming transaction without a link is ordinary income.
- One refund links to one purchase; a purchase can have many refunds. A credit
  that covers several purchases is split first, and each part is linked.
- Both sides belong to the same family; they may be in different accounts and
  currencies.
- The refund is money coming in (negative entry amount) and the purchase money
  going out (positive). Neither may be a transfer leg, a split parent, pending
  or excluded. A split part can be linked on either side.
  `Transaction#refund_link_blocker` returns the reason a transaction can't be
  linked, for both validation and the link dialog.
- The refund is dated on or after its purchase.
- Confirmed refunds on a purchase add up to at most the purchase amount, each
  converted to the purchase's currency at the refund's date. When a rate is
  missing the link is allowed and `Refund#cap_unverified?` is set.
- Linking copies the purchase's category to the refund unless the refund's
  category is locked.

## When the rules run

The rules run when a link is created, moved or confirmed, not on every later
save. A bank sync that edits either side afterwards must never make the link,
or the entries, unsavable:

- Amount and date changes from a sync keep the link. The purchase's net cost
  is clamped at zero.
- A sign flip on either side, or either side becoming a transfer leg, removes
  the link and records a `DebugLogEntry` in the `refunds` category.
- User edits save with the `:user_edit` validation context, which adds
  `Entry#refund_link_rules_still_hold`: a purchase can't drop below what was
  refunded or move after its first refund, and a refund can't move before its
  purchase or above what is left. Only the changed attribute is checked.
- Deleting either transaction deletes the link (`dependent: :destroy`, and
  `on_delete: :cascade` on both foreign keys); the other side stands alone.

## Accounting

A confirmed refund counts through its purchase. The purchase is reported at its
net cost: its amount less what its confirmed refunds gave back, each refund
converted to the family currency at its own date, never below zero. The
refund's own row is left out of every report. So the money is never income, and
it lowers spending in the purchase's month, category, tags and account; account
balances are untouched. A pending (suggested) refund changes nothing, and an
excluded or pending refund gives nothing back yet. An excluded purchase takes
its refunds out of reports with it.

- `IncomeStatement::ScopedTransactionsQuery` does this for every income
  statement query: `converted_amount_sql` nets the purchase and
  `confirmed_refund_excluded_sql` drops the refund row. `Totals`
  (through `reportable_conditions_sql`), `FamilyStats`, `CategoryStats` and
  `DailyExpenseTotals` all use them, so budgets, the dashboard, both Sankeys
  and insights follow. A new query over income or expenses must use both.
- The Reports page builds some breakdowns in Ruby. They use
  `Transaction.excluding_confirmed_refunds` and pass
  `Refund.refunded_totals` to `ReportsController#report_amount_converter`.

## Neighbouring features

- `Transfer` refuses a refund-linked leg, auto transfer matching skips them,
  and the "set as transfer" rule action leaves them alone without failing the
  run.
- `Transaction#splittable?` is false for either side of a link.
- Creating, confirming or destroying a link touches both entries, because
  report caches key on `Family#entries_cache_version`.
