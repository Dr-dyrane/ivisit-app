# Evidence and lifecycle notifications — integrated source review

Base App: 2b1de74a. Console exact production mirror: e27846dc; isolated consumer candidate d36af524. This review neither applied hosted SQL nor wrote hosted rows.

## Verification evidence

Existing evidence domain is organization/facility verification, not a separate Documents product. Existing provisioning action from 441fb419 accepts an explicit organization and either exact facility or null, appends 1–3 verified actor-private file descriptors, returns exact document IDs and status, and preserves operational verification. Existing platform review RPC returns documentId, organizationId, facilityClaimId, status, reviewedAt and reviewedBy.

Console candidate reuses onboarding uploads, identity projection, existing recipient-private paths and provisioning RPC. A prepared batch is immutable; loss of receipt keeps the exact paths for retry. No cleanup is attempted after submit, since a rejection on retry may follow an earlier commit. A consumer must persist the exact descriptor batch in a scoped authenticated recovery state before invoking; never store actual file content or signed URLs. The CTA is intentionally not wired; do not call this completed.

Approvals currently retrieves facility rows and their claim-linked or facility-specific evidence. This misses organization-only (facility null) evidence, and newly pending evidence on a verified facility is not in the pending facility queue. Add a document review category in the existing Approvals workspace; don't reopen a claim or mark a verified facility pending. Platform admin is the reviewer. Organization admin sees their own org metadata; only uploader or platform admin may open actual files. Use on-demand 60-second signed links and scope validation. No new domain or receiver.

**Storage release gate:** the existing own-path DELETE RLS guards already-linked rows. The append transaction's FOR SHARE object lock does not alone prove the cross-transaction Storage API deletion protocol: a delete may have observed no linked document before attachment committed. Test that race with disposable synthetic uploaded files under controlled Storage API access, including deletion in flight and commit receipt loss. Do not mutate a real person's documents. No speculative trigger/DDL added; if the actual race fails, fix only the proven primitive using the existing pillar workflow.

## Trusted lifecycle notification ledger

| Domain/transition | Current authority or proposal | Recipient and destination | Proof/limitation |
|---|---|---|---|
| Emergency/assignment, arrival, completion/cancellation | Existing canonical RPCs, emitter service-only | Specific patient and assigned operator where existing contract requires; existing emergency destinations | Existing implementations; no new generic notification |
| Payment | Existing canonical committed payment producer | Actual payment owner, exact receipt ID; Console route independently scopes payment | Existing source and live-history evidence in current map; not rerun against live |
| Support status open/in_progress/resolved/closed | Existing candidate d7151759 AFTER authorized row update; status must change and identity/id stay unchanged | Actual ticket owner; no assigned-agent or broadcast copy; patient route view_ticket exact owner and ID | Local fixture PASS (RLS, private content, no-op/replay, rollback, reopen). Console route has no exact support ticket deep-link; do not fabricate a record destination. |
| Verification evidence uploaded/reviewed | Existing append and review receivers, no approved canonical notification route verified for organization-only evidence | Actual uploader still entitled to same org, not all admins/patients | Not added: need explicit scoped destination, no document name/note in notification, status change only; prove recipient role changes and source transaction first. |
| Deferred insurance/content/subscribers/funding scope | No new product behavior approved here | None | Do not synthesize notifications for arbitrary updates or new business features. |

Canonical emitter deduplicates recipient + event key, verifies exact replay payload and is service-only. Keep existing recipient isolation; no new client notification inserts. Support notification stays candidate until hosted temporary delta, exact fixture/rollback proof and pillar/timeline reconciliation.

## Synthetic receipts rerun
- App PGlite post-registration-evidence.test.mjs: PASS (scope, association, storage metadata, receipt/retry, atomic rollback, unchanged verification status).
- App assert_support_notification_fixture.cjs: PASS (exact lifecycle, recipient, replay/no-op, RLS, private content, rollback, reopen).
- App helpSupportDeliveryBehavior.test.cjs: 17/17 PASS.
- Console onboarding adapter/cleanup/correction suites: 3 suites, 11/11 PASS; data-contract guard 722 high-confidence references, no new phantom columns.

No live release or mutation, no new migrations, no patient data accessed. Remaining evidence CTA and lifecycle decisions are explicit gates, not claims of completion.
