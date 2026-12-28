# Live legacy Visit ID and card-settlement ACL closure (2026-12-27)

- Linked rollback rehearsal passed before deployment; baseline re-read showed four missing mappings and broad grants.
- Temporary deployment `20261228035000` applied only the four guarded legacy Visit registry inserts and explicit service-only card settlement grants. No clinical Visit rows, IDs or function bodies changed.
- Fresh linked read: 6,865 mappings; zero missing, duplicate labels or wrong-owner/type mappings. Both `complete_card_payment(text,jsonb,numeric)` and `fail_card_payment(text,jsonb,text)` deny anon/authenticated and allow service_role. Effective function body MD5s: `b63e8226136d0d42c1b28eb7920a2584`, `94624302a8f234a79ce7a4bbdd4042e1`.
- Source ACL absorbed into existing Emergency Logic pillar. Exact applied SQL preserved under `live-contracts/20261228035000_legacy_visit_registry_and_card_acl.applied.sql`; temporary SQL removed, remote tracking repaired as reverted. Linked migration list confirms the 11 existing pillars and no temporary version; linked dry run says remote database is up to date.
- Independent source branch; reconcile concurrently changed upstream history before promotion. No payout or clinical operation was executed.
