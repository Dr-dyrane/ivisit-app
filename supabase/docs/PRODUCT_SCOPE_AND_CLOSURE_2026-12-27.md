# Product scope and backend closure — 2026-12-27

Founder decision: ship and operate the current healthcare coordination model; do not expand it merely to make every CRUD action available.

## Future features (deferred until company traffic and demand justify revisiting)
- Operator-created patient appointments: explicit consent, availability, cancellation, patient notifications; no impersonated bookings.
- Expanded wallets: consider organization funding if necessary for actual cash-fee settlement; patient withdrawals and transfers are not part of current scope.
- Insurance adjudication: distinguish policy verification from authoritative eligibility, coverage, claims, and settlement; revisit only with demand and partner/authority requirements.
- Content and subscriptions: deliberate editorial publishing and subscriber lifecycle operations; no presumed new paid subscription offering.

These four are roadmap options, not defects or current release gates. Preserve existing reads and existing patient/service paths. Revisit when real traffic and validated business demand are present, and check original history and actual consumers before any expansion.

## Eight approved current fixes
1. Scoped staff departure preserving personal account and clinical, staffing and audit history.
2. Post-registration verification evidence via existing Records/Verification, Approvals, storage and role-scoped receiver.
3. Trusted lifecycle notifications for existing committed business events and their proper recipients.
4. Existing organization payouts: close original authority and settlement gate, then re-enable existing role-scoped Console workflow; not general-purpose finance expansion.
5. Repair four missing Visit display-ID registry mappings without modifying Visit IDs, display labels or clinical rows.
6. Reconcile the two live settlement RPC grants with canonical service-only authority; preserve behavior.
7. Merge corrected 11-pillar Console mirror; no unrelated UI churn.
8. Consolidate genuinely redundant layered SQL definitions only after clean replay equivalence for effective functions, grants, triggers and policies; no production change for equivalent source cleanup.

Acceptance separately: 71 original workflow register against patient App with screenshots and exact proof, native PWA and physical-device review. All changes follow existing canonical App pillar contribution rules, temporary deployment/reconciliation practice, and Console mirror sync. No new tables or parallel business writers merely to address a visual path.
