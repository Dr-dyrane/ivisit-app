# Hospital bed category, pricing and payment lifecycle — 2026-12-24

## Context and decision

The Hospital Console audit exposed a shared backend contract defect, not a patient-app redesign requirement. The patient app already sends its selected room category as bed_type and requested quantity as bed_count. The previous create_emergency_v4 receiver did not persist them reliably; the availability trigger inferred ICU from clinical specialty. In the reproduced case (five beds free, two ICU), booking ICU reduced aggregate free beds to four while ICU remained two. The earlier aggregate-only E2E matrix could pass despite this. Patient release, cancellation and payment must restore the actual reserved category, never a guessed category.

A second defect: patient checkout displays room-category rates, but request creation could use a generic service rate. Pricing CRUD and the legacy availability writer also had insufficient authorization handling when the operator profile was absent. The previous snapshot normalizer was not attached; simply reattaching it would risk setting the hospital to full when only bed availability was exhausted, excluding it from ambulance dispatch. Do not restore that old normalization trigger indiscriminately.

## Scope and canonical ownership

- Logistics (20260219000300): add card_bed_hold_intent_id and card_bed_hold_expires_at on the existing request row, rather than a duplicate reservation table.
- Emergency Logic (20260219000800): persist request bed category and quantity; normalize aliases, project free stock using the same inventory rules as the patient app, resolve a category quote, reserve/release transactionally with a hospital row lock; preserve configured sibling categories and pricing metadata. Existing category-specific operator pricing and aggregate availability commands now enforce authorization and maintain consistent stock and alias pricing. Existing cash, card and wallet lifecycle contracts retained.
- Automations (20260219000900): update_resource_availability handles the exact category and quantity on state transitions, without double-counting a card hold; guards reject invalid hospital capacity and deletion of a still-active bed reservation. The separate ambulance branch is preserved. A bounded reconciliation queue and cron entry protect abandoned/cancelled payment holds.
- Core RPCs (20260219010000): maintain the canonical admin update and cash approval definitions, including the later cash RPC override. Patient payload and UI are unchanged; the console consumes the same schema and types.

The category mechanism is data-driven. Standard/general/ward and ICU aliases are handled, and private, maternity, pediatric, isolation or custom categories use their existing snapshot entries rather than a new column or hardcoded category branch. A category must be configured and have availability before a request succeeds. Aggregate counts, category counts and total capacity must remain coherent; an aggregate-only edit must not silently steal capacity from a distinct category. No change to the legacy single-room quote multiplied by bed count was introduced silently; any customer-facing quantity-price policy change needs its own product decision.

## Payment and dispatch invariants

- Cash approval and wallet settlement reserve the selected category and settle fees atomically. Exhausted stock rolls back the request/payment change. Card initiation binds a provider intent, establishes a stock hold before returning the client secret, and fails safely when availability is exhausted. Repeated initiation and successful capture do not reduce stock twice.
- Cancellation/expiration does not release a potentially captured card hold merely because a clock elapsed. Confirm provider cancellation or full refund evidence first. The webhook/reconciliation path handles late successes on cancelled requests, stale failure events and idempotent refunds without distributing funds to a cancelled request.
- Worker reconcile-card-beds is service-only, authenticated with a dedicated secret; do not expose the hold/release/claim/list RPCs or worker credential to clients. Its cron job ivisit-reconcile-card-beds runs once per minute using enqueue_card_bed_reconciliation. Matching edge secret and Vault URL/secret must be provisioned for each deployment; never commit them. A fresh environment must configure the worker before enabling card checkout and the cron job. Preserve the existing webhook verification policies.
- Bed exhaustion must not disable ambulance dispatch or reserve an ambulance. Existing dispatch rules remain separate.

## Verification and deployment record

Reviewed temporary migration 20261224223000_hospital_bed_contract.sql was explicitly approved, deployed via the linked CLI and then absorbed into the four canonical pillars. Approved SQL SHA256: 25AB1F274B17C46C2308C8740E448B65A9659F447FCBE1B38E3478F8F7568FC7. A coordinated cutover checked no active legacy bed requests or linked pending card requests, temporarily guarded new bed checkout, deployed create-payment-intent and stripe-webhook plus the new reconciliation worker, verified authenticated/unauthenticated worker responses, enabled scheduled reconciliation, and removed the temporary guard. A catalog-only check matched all 28 changed function bodies to the consolidated source. The temporary history version was repaired as reverted; linked and local histories now contain the same 11 pillars and dry-run reports up to date. Generated schema, API reference and public database types were synchronized to Console.

Evidence:
- 68 patient repository Node tests passed, including extended category assertions and edge-routing mocks.
- Exact migration and real multi-session last-bed race were verified in a disposable PostgreSQL fixture: only one request succeeds, release restores exactly one, no duplicate/partial inventory writes.
- Linked existing E2E matrix expanded with --verify-bed-categories --verify-linked-category-fixtures: 14 scenarios, 191/191 assertions. It covers the original lifecycle, category isolation and restoration, custom rooms, cash, wallet, synthetic provider receipt/card settlement and dispatch. Exact fixture cleanup removed 217 artifacts; repeat cleanup found zero. Keep the existing safety gates and explicitly tagged fixture strategy; do not run real payments in the harness.
- Card/provider routing and reconciliation were tested with mocked provider events and a synthetic receipt, not a real Stripe charge. A physical patient-app device replay and actual Stripe test-mode payment remain separate verification evidence; do not describe either as completed. No patient application source or real charge changed in this release.
- Monitor scheduler failures and stale holds read-only after deployment; investigate any real anomaly before additional writes.

Reproducibility: use repository-defined linked Supabase CLI workflow in CONTRIBUTING.md, not an alternative local infrastructure stack. The augmented harness and test scripts live alongside the original E2E matrix, not in a new test framework. Re-run the existing drift and cleanup guards after any pillar change.

## Future changes

Do not create per-category reservation columns or an additional stock ledger simply to add a new room category. Reuse the authoritative hospital snapshot, scoped pricing and the existing request row. Keep the existing patient contract backward-compatible and expose management actions only when backend capability is proven. Changes outside this hospital path need their own audit and approval.
Final consolidation checks: 38 tables and 80 referenced RPCs, zero missing tables/columns/RPCs and zero stale/unresolved signatures. Global cleanup dry-run zero planned side effects, project reference and mirror/tip guards passed. The generated no-argument type representation exposed a test-only parser defect; its bounded Args matching and regression test now prevent borrowing a neighbouring RPC signature.
