# Sama Business — Global Product Blueprint

**Document status:** Proposed product baseline  
**Version:** 1.0  
**Date:** 2026-11-28  
**Repository:** `asamh11/sama-business`

## 1. Product direction

Sama Business is a modular business-management platform for small and growing companies, retailers, wholesalers, service businesses, and multi-branch operators. It should combine reliable accounting with day-to-day operational workflows rather than present isolated screens that do not share a consistent data model.

The product promise is:

- Simple daily operations on a phone.
- Full accounting control and drill-down on larger screens.
- One trusted financial and inventory record across branches.
- Arabic-first experience with complete RTL/LTR and localization support.
- Partial offline operation with explicit synchronization status.
- Extensible modules and country-specific compliance packs.

The initial commercial wedge should be **retail, wholesale, distribution, and service businesses**. The core must remain industry-neutral; specialized workflows (telecom balance, accessories, maintenance, private stock, and similar business-specific concepts) belong in optional vertical packs, not inside the accounting kernel.

## 2. Product principles

1. **Accounting integrity before dashboard polish.** A balanced journal is necessary but not sufficient; account nature, currency, period, source document, and authorization must also be valid.
2. **One source of truth.** Posted transactions are represented by immutable ledger and stock movements. Corrections use reversals or adjustment documents, never silent edits.
3. **Server-authoritative posting.** The client may prepare drafts and previews; the database validates and atomically posts the financial and stock effects.
4. **Tenant isolation by construction.** Every tenant-owned record, view, RPC, storage object, and report must enforce the same organization boundary.
5. **Offline is explicit, not simulated.** Offline-created work is a local draft in a visible outbox. It is not reported as posted, paid, synchronized, or reconciled until the server confirms it.
6. **Modular, not monolithic.** Business capabilities live in feature modules with typed contracts. Shared money, permissions, audit, and posting rules live in common domain services.
7. **Localization is an extension point.** Currency, tax, chart of accounts, e-invoicing, and legal document rules are configured through country packs rather than hard-coded globally.
8. **AI assists; humans authorize.** AI can classify, extract, explain, and prepare drafts. It must never directly post a financial transaction or override server-side checks.

## 3. Competitive baseline to meet

This is a capability benchmark, not a claim that Sama already matches these products.

| Benchmark | Publicly documented capability | Sama Business requirement |
|---|---|---|
| QuickBooks | The mobile app supports everyday tasks while the web experience exposes deeper accounting, reconciliation, reporting, approvals, and inventory workflows. | Keep phone workflows fast and focused; expose advanced accounting and controls without hiding them from authorized users. |
| Zoho Books | Inventory includes item records, SKUs, stock levels, reorder points, stock adjustments, and connected sales channels; the product also documents bank reconciliation and connected banking. | Build a complete item/warehouse/movement model, reorder control, and bank reconciliation instead of treating stock as a single quantity field. |
| Odoo | Accounting documentation covers multi-company, multi-currency, branches, localization packages, customer/vendor balances, and period closing. | Design multi-entity boundaries, exchange-rate history, branch reporting, localization, receivable/payable subledgers, and period locks as first-class capabilities. |

Sources:
- Intuit, QuickBooks mobile and web workflows: https://quickbooks.intuit.com/learn-support/en-us/help-article/compare-products/get-done-quickbooks-mobile-app-web/L9YN5gwQw_US_en_US
- Zoho Books, accounting software features: https://www.zoho.com/in/books/accounting-software-features/
- Odoo 18, Accounting and Invoicing: https://www.odoo.com/documentation/18.0/applications/finance/accounting.html
- Odoo, multi-company: https://www.odoo.com/documentation/18.0/applications/general/companies/multi_company.html

## 4. Target architecture

### Current technology baseline

- **Web application:** Next.js + React + TypeScript.
- **Database and identity:** PostgreSQL and Supabase Auth/API.
- **Business rules:** SQL transactions/RPC plus typed TypeScript domain helpers.
- **AI integration:** Supabase Edge Function with external model provider.
- **Money representation:** integer minor units and `bigint` in application code; decimal-safe PostgreSQL types/integers at persistence boundaries.
- **Quality:** GitHub Actions, TypeScript checks, unit tests, pgTAP, and Next.js build.

The existing repository is an evolving foundation, not yet a production-complete ERP. Every component below must be implemented and tested before it is labelled complete.

### Domain modules

| Module | Owns | Must not own |
|---|---|---|
| Identity & tenancy | users, organizations, memberships, roles, branches, invitations | journal arithmetic |
| Master data | customers, suppliers, products, units, tax codes, currencies | posted ledger balances |
| Accounting | chart of accounts, journal entries/lines, periods, reversals, opening balances | UI presentation |
| Sales | quotes, sales invoices, credit notes, receipts, customer-facing documents | direct stock edits |
| Procurement | purchase orders, supplier bills, goods receipts, supplier payments, debit notes | direct ledger mutation from UI |
| Inventory | warehouses, stock movements, transfers, counts, valuation layers | manually stored stock-on-hand |
| Cash & banking | cashboxes, bank accounts, payments, reconciliation, transfers | arbitrary journal writes |
| Reporting | trial balance, general ledger, P&L, balance sheet, cash flow, AR/AP aging, inventory valuation | fabricated defaults |
| Workflow & audit | approvals, immutable audit trail, period locks, notifications | changing posted history |
| AI & automation | OCR, classification, draft preparation, insights, anomaly explanations | autonomous posting |
| Offline & sync | local cache, draft outbox, retries, conflict inbox, sync receipts | claiming offline drafts are posted |

### Required transaction flow

1. User creates a source document as a draft.
2. Client validates format and provides a preview only.
3. Server revalidates tenant, role, period, account type, currency, totals, stock, and idempotency.
4. A single database transaction writes the source status, journal, stock movements, subledger movements, and audit event.
5. Server returns the canonical document ID, posting ID, and resulting status.
6. Client refreshes from the server; only then is the document marked posted.

Every posting operation must be idempotent. Repeated requests with the same key and same payload return the original result; reusing a key with a different payload must fail.

## 5. Global accounting and inventory requirements

### Accounting

- Double-entry journal balanced independently for each currency.
- Account-type validation for each transaction type.
- Immutable posted journals and auditable reversals.
- Explicit fiscal periods, close dates, and lock checks inside the posting transaction.
- Opening balances with source, effective date, balancing account, and duplicate prevention.
- Customer and supplier subledgers reconciled to control accounts.
- Separate original-currency and functional-currency values, rate, rate date, and realized/unrealized FX handling.
- Tax policies configurable by jurisdiction; no global hard-coded tax percentage.
- Standard reports: general ledger, trial balance, journal, P&L, balance sheet, cash flow, AR/AP aging, tax summary, and inventory valuation.

### Sales and procurement

- Cash, credit, partial payments, multiple receipts/payments, refunds, and credit notes.
- Customer and supplier statements built from append-only movements.
- Purchase receiving can be partial and is separate from supplier invoice/payment where the workflow requires it.
- Sales and purchases post their accounting, stock, taxes, and subledger impacts atomically.
- Approval thresholds and attachment/document audit trail.

### Inventory

- Stock is scoped by organization + branch + warehouse + product + unit.
- Every receipt, issue, transfer, count, return, and adjustment has an immutable source movement.
- Branch transfers create linked issue and receipt movements.
- Negative stock policy is explicit and enforced on the server under concurrency.
- Cost method (weighted average or FIFO) is configured and tested; historical costs never change when product master cost changes.
- Serialized/lot/expiry tracking is an optional capability, not a mandatory complexity for every business.

## 6. Hybrid and partial offline contract

Offline support must be released in controlled layers:

**Offline-ready first**
- Cached reference data with a visible last-sync timestamp.
- Draft invoices, estimates, expenses, and notes stored locally.
- A queued outbox with stable client-generated IDs and idempotency keys.
- Read-only access to cached products and previously synchronized documents.
- Retry, backoff, duplicate detection, and a conflict inbox.

**Must remain online-confirmed**
- Posting a journal, invoice, receipt, supplier payment, stock transfer, period close, or user/permission change.
- Any workflow requiring a live credit limit, fresh stock availability, current FX rate, or approval authority.

An offline draft must never be displayed as a posted invoice, a collected payment, or available stock. Local financial data needs an explicit device-security and data-retention policy before broad offline release.

## 7. Experience standard

- Mobile-first daily-action home: sell, purchase/receive, collect, pay, expense, scan, and search.
- Advanced center: journals, ledgers, approvals, reconciliation, period close, and reports.
- Global search with filters and direct record navigation.
- Accessible forms, keyboard support, clear validation, recoverable errors, and empty/loading/stale states.
- Complete Arabic and English coverage, RTL/LTR layout, locale-aware dates/numbers, and per-user formatting preferences.
- No success badge, percentage, or “balanced” claim unless computed from a successful authoritative response.

## 8. Security and resilience baseline

- Tenant-isolation tests for every table, view, RPC, file bucket, search endpoint, and report.
- Explicit GRANT/REVOKE review, least privilege, safe `SECURITY DEFINER` search paths, and no application DDL/TRUNCATE rights.
- Rate limiting and fail-closed quota enforcement for paid external services.
- Secrets only in server-side secret stores; never in client bundles or repository files.
- Backup coverage for database, Auth, Storage objects, and required project configuration.
- Restore drills to an isolated environment with record, ledger, and file verification.
- Observability for failed postings, sync failures, database errors, external provider latency, and suspicious authorization failures.

## 9. Definition of done

A feature is **not complete** because the screen exists or a happy-path demo works. A feature can be marked production-ready only when it has:

- a documented domain contract and permissions matrix;
- database constraints/RLS and additive migration where needed;
- unit tests and database integration tests;
- tenant-crossing and idempotency tests;
- UI loading, empty, success, stale, and error states;
- a verified impact on existing data and a rollback/recovery plan;
- passing CI and a reviewed pull request.

