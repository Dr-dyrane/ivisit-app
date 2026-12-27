# Backend authority audit — December 27, 2026

## Method and scope
Read App-owned 11 pillars, CONTRIBUTING, Git history, installed function/ACL/RLS/trigger catalog, existing tests, and both consumers. No patient records inspected or changed. The console is a consumer, not a second backend. No Docker, new table, or permanent fix migration.

## Verified installed contracts
- Hospital candidate search, additional hospital request, organization provisioning, evidence review, retirement request/list/resolve/approve; ambulance staffing/retirement; pricing override retirement. Do not duplicate them. Exact lifecycle and permissions remain the release gate.
- Scheduled booking currently books for auth.uid(); operator booking for another patient is not covered. Design explicit target/permission/consent/attribution first, preserving existing patient signature.
- Post-registration evidence append to approved organization/facility: existing document review and claim contracts cover initial/pending cases, not yet an approved-facility append. Reuse organization_verification_documents and ownership, never standalone documents.
- Staff: linked doctor identity continuity protection exists in historical 62117630, not installed. Existing delete_user_by_admin deletes auth identity and threatens visit/history linkage. Retirement is scoped access lifecycle, not account deletion. Resolve active assignments/cases, keep history; distinguish staff membership from personal patient access.
- Insurance: live policies/coverage RPCs allowed anonymous/cross-patient execution. Narrow candidate makes reads self or trusted service only; matches installed aggregate ordering and absence of insurance_network (no new table). Rollback proof passed anonymous ACL denial, authenticated cross-account denial, own empty policy/coverage response, service read. No records written. This does not validate insurance financial authority.
- Insurance owner RLS currently permits trusted columns (verified, status, coverage). App submission uses client defaults. Separate financial trust gate: distinguish user assertions from verified coverage, enforce trusted verification/claim input; no invented coverage or admin approval.
- Support owner ALL and broad column grants permit assignee/status/priority changes; App silently persists failed live submission locally. Keep patient create/read and meaningful replies; staff-only assignment/status, explicit pending/retry vs submitted, notifications from canonical producer.
- Wallet: canonical payment/settlement RPCs exist. App-facing payment intent credits patient, not organization, even if org ID supplied by Console. Existing payout edge has role/scope check but balance reserve, finite positive amount, idempotency/concurrency and pending/failure settlement need proof. Do not enable unsupported org top-up.
- News public published read, subscriber public signup/admin read; no installed operator lifecycle writer. Preserve historical service-role tests as service proof, not operator proof.
- Notification emitter service-only and payment producer installed; other domains' timestamp triggers are not notifications. Event contract must be role/recipient-scoped, meaningful, deduplicated and cross-app; no blanket spam.

## Release boundary
Console v1.0.53 non-map exists independently. Map is separate provider experience; do not deploy map experiments or backend unverified commands in stable release. This candidate is a narrow privacy remediation and no business-state mutation.

## Installed narrow privacy remediation
Exact rollback-tested DDL applied atomically to the linked project. Both anonymous RPC calls were denied via the live API and service synthetic empty read passed. No data rows were changed. The financial verification gate remains separate.

## Support owner lifecycle authority candidate
Existing owner/admin row policy retained; direct status/assignment/owner/org changes and owner deletion are blocked by a row trigger, preserving owner create, text/category/priority edits and genuine admin/service actions. Synthetic rollback proof executed against exact linked catalog; both existing platform admin and service roles verified, no support or patient rows touched. Requester priority remains an intentional input, not verified clinical triage.

Installed: exact rollback-tested trigger applied atomically, positive/negative synthetic checks repeated, live catalog confirms enabled trigger and no direct anonymous/authenticated execute access. Zero real ticket/patient mutations. Existing owner/admin RLS unchanged.

## Staff identity continuity candidate
Recovered historical 62117630 existing RPC and profile sync change; added NULL actor-role denial (previous NOT IN check admitted missing profile). Disposable PGlite fixture passed all owner/scope, linked role/provider/org edit denials, unchanged identity edit and unlinked role edit, explicit/unassigned association preservation, single verified facility inference and retirement exclusion. Exact linked rollback compiled both existing definitions, preserved function ACL and trigger, and verified missing actor and admin/no-target behavior. No live staff or patient rows changed. This does not implement retirement; scoped access retirement still needs its own continuity contract.

Installed: scoped existing staff RPC/sync definitions atomically applied and catalog verified; real identities untouched. Missing role denial, linked identity continuity and sole verified facility rule now live. No permanent migration added.

### App Support delivery candidate — 2026-12-27

The previously live owner lifecycle guard remains unchanged. App client no longer substitutes a fabricated local/open ticket when insert or receipt fails. The canonical authenticated actor and exact server UUID/owner receipt govern submission; no paused offline mutations or automatic retries. Failed sends preserve the composer and display an explicit unconfirmed-delivery warning; account changes isolate composer and ticket history. Persisted legacy ghost/unowned records cannot be displayed as confirmed; original legacy storage is not transmitted. Canonical in_progress remains active rather than misclassified as resolved. 17 new focused behavioral checks plus the Ask iVisit contract, all 86 App Node test cases, and Babel transformation of changed modules passed. No schema changes, new migration, live ticket, or production deployment. The old cross-repository support field guard still expects legacy Console function names/allowlists; its unchanged failure is not an App-client regression. Hold App push until the existing cleanup-apply workflow is reviewed and App-native validation/release is authorized.
