# Organization payout readiness release - 2026-12-27 PT

- App source 6d88d232 is on origin/main; create-payout deployed as ACTIVE v36 with JWT verification enabled. Only this existing Edge Function changed; no migration, schema, credential, webhook or provider configuration change.
- 15/15 mocked handler checks and the existing finance contract passed. Hosted unauthenticated readiness returned HTTP 401.
- Read-only production registry aggregate: 0 organizations have a connected Stripe account; 0 active connected organizations. The Stripe platform account is active. No positive real connected-account readiness or bank settlement can be claimed until an organization connects and is eligible.
- Each scoped readiness request and each withdrawal checks current exact provider account and live mode. The support for payouts is shipped fail-closed; no real withdrawal, transfer or charge was attempted.
- App frontend did not change; a new patient mobile build is not required by this release.
