# Sama Business — Delivery Roadmap

**Baseline:** Global Product Blueprint 1.0  
**Working branch:** `fix/critical-audit-2026-11`  
**Production stance:** Not approved until all release gates pass.

## Release 0 — Protect the accounting foundation

**Goal:** Make the current product safe to test and develop.

- [x] Separate remediation branch; keep `main` untouched.
- [x] Preserve journal money as exact strings across the browser/RPC boundary.
- [x] Reject malformed thousands separators in amount parsing.
- [x] Fail closed if AI quota cannot be verified.
- [x] Recheck tenant membership in invoice update policy and prevent organization re-parenting.
- [x] Add supplier payable account configuration and validate account nature.
- [x] Add branch-scoped stock balances and branch-scoped sales availability checks.
- [x] Stop the executive dashboard from asserting balance when data is absent/failed.
- [x] Run core, web unit, database migration, and pgTAP jobs in CI.
- [ ] Add a clean Next.js production build to CI and verify it passes on this branch.
- [ ] Resolve every CI failure before requesting merge.

**Release gate:** CI green; no production database touched; source data unchanged.

## Release 1 — Complete accounting subledgers and document posting

**Goal:** Ensure every customer/supplier transaction reconciles to the general ledger.

1. Define a canonical party model for customers and suppliers, including contacts, currency, terms, and tenant ownership.
2. Add append-only party movements and statements; prevent client-edited running balances.
3. Implement receipts, partial receipts, supplier payments, refunds, and reversals.
4. Implement sales posting with cash/credit/partial-payment allocation.
5. Implement purchase posting and goods receipt atomically.
6. Add payment allocation to one or more invoices with overpayment policy.
7. Add source-document to journal/subledger drill-down.
8. Create an RPC contract inventory and automated UI-RPC-to-SQL parity test.

**Acceptance scenarios:** cash sale, fully-credit sale, partial receipt, split receipts, supplier bill, partial goods receipt, supplier payment, return, duplicate request, failed request retry, cross-tenant attempt.

## Release 2 — Inventory and branch operations

**Goal:** Trust every stock number and cost.

1. Introduce warehouse/location dimension beneath each branch.
2. Build opening stock, receiving, issue, transfer, count, return, and adjustment movements.
3. Choose and document weighted-average or FIFO; implement it in server-side posting logic.
4. Store historical movement cost; do not recalculate past COGS from the product's current cost.
5. Enforce availability with row locks/atomic updates at warehouse level.
6. Add reorder points, stock aging, slow-moving items, and inventory valuation.
7. Migrate unassigned legacy stock only through a reviewed allocation/transfer workflow.

**Acceptance scenarios:** cross-branch sale rejection, branch transfer, partial receipt, two purchase costs then sale, concurrent sale attempts, returns, stock count, and valuation reconciliation.

## Release 3 — Financial control and reporting

**Goal:** Move from transaction entry to dependable management control.

- General ledger with source drill-down and reliable pagination.
- Trial balance and account balances by currency and period.
- Profit & loss, balance sheet, and cash flow.
- Customer/supplier aging, collection forecast, and statements.
- Cashbox/bank reconciliation and unmatched transaction queue.
- Fiscal calendars, lock dates, closing checklist, and reversal controls.
- Approval workflows based on role, amount, and transaction type.
- Saved report filters, exports, and reporting snapshots with data timestamps.

**Acceptance:** all report totals reconcile to the same ledger/subledgers and the exact period/currency scope is visible.

## Release 4 — Mobile-first experience and partial offline

**Goal:** Keep phone workflows fast without weakening financial truth.

- Redesign navigation around daily actions and a contextual advanced center.
- Global search across customers, products, invoices, journal references, and barcodes.
- Offline read cache and local draft outbox with stable IDs and sync status.
- Conflict inbox; no silent last-write-wins for business documents.
- Online-only confirmation for posting, collections, supplier payments, stock movement, and closing.
- Accessibility, RTL/LTR, responsive layouts, and localization tests.
- Instrument flow completion, error rate, time-to-first-action, and sync reliability.

## Release 5 — Internationalization and ecosystem

**Goal:** Make the platform configurable for more than one country and business type.

- Country localization packs for tax, chart templates, legal invoice fields, and e-invoicing connectors.
- Multi-currency rates with source/date and realized/unrealized differences.
- Multi-company consolidation and controlled intercompany documents.
- Public, versioned API and webhooks with scoped tokens, rate limits, and audit.
- Import/export mappings and migration tools from spreadsheets and other accounting platforms.
- Optional vertical packs for retail, distribution, telecom balance, accessories, maintenance, and services.
- Android package through a documented mobile wrapper only after core offline/sync contracts are stable.

## Release gates — never bypass

A release may not be called production-ready until:

1. Core tests, all web tests, full web build, migrations, and database integration tests pass.
2. UI RPC parity check reports zero missing definitions and no undocumented signatures.
3. Tenant-isolation tests pass for tables, views, RPCs, storage, and search.
4. Payment, posting, idempotency, period lock, currency, and stock concurrency scenarios pass.
5. Backup and restore are verified in an isolated project, including Auth and Storage objects.
6. Performance tests use realistic tenant, document, and line-item volumes.
7. A reviewer approves the accounting rules and the deployment plan.
8. A rollback plan and customer communication plan are recorded.

## Current scope and exclusions

- The active branch is a controlled remediation/development branch; `main` is not changed.
- No production migrations or customer-data writes are permitted from CI.
- A green local migration test does not prove that a real production backup can be restored.
- Features are not to be advertised as available until their full server workflow and acceptance tests are complete.
