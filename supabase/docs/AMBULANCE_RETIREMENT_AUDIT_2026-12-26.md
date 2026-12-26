# Ambulance retirement: canonical contract audit (2026-12-26)

## Decision: retirement, never ordinary hard deletion
Audit of App HEAD 079c6ceb and the linked public schema, against Console V322 (fc9a4deadef7). Read-only; no app records, schema, grants, migrations, or production deployment changed.

- All 11 canonical local/remote migration versions match (linked CLI); live generated types expose staffing and readiness, but no ambulance retirement receiver/field.
- Seven targeted live catalog predicates passed: no retirement marker/constraint, no retirement receiver by function name or retirement-like UPDATE body, authenticated DELETE still granted, emergency request FK SET NULL, both responder/staffing history FKs RESTRICT, status receiver service-only, staffing/readiness authenticated. Existing shared live guard passed 16/16, including scoped ambulance management and nearby ambulance lookup.
- Canonical Logistics 0003, Security 0007, Emergency Logic 0008, Automations 0009, Core RPCs 0100: idle DELETE only checks current_call, not historical associations. A never-staffed legacy unit could lose historical request association through SET NULL; staffed units may fail deletion via history FKs.
- Offline is a reversible operational state, not a retirement contract. update_ambulance_status is service-role-only. Existing staffing can reattach an offline unit; availability automation can restore available on some lifecycle paths. The current readiness snapshot protects dispatch, but must not be the sole protection from a permanent retirement.
- Console V322 correctly suppresses delete. Legacy deleteAmbulance service performs a direct DELETE, which is not an authorized retirement command. Do not resurrect it.

## Proposed minimal contract (not installed)
Use existing ambulance table, existing staff assignment/history, emergency requests/assignments, admin audit log and canonical notifications. No new tables. Adopt Hospital's durable retired_at marker on ambulance, keep status offline for compatibility, preserve unit ID and all historical links. Scope admin or exact owning org_admin; deny ambiguous/conflicting hospital and organization ownership, other roles, and anonymous actor. Never silently delete or reassign a patient request.

A dedicated scoped receiver is justified only because neither existing status nor staffing commands expresses permanent retirement. Lock the unit and coordinate with existing dispatch/offer/staffing writers; block active current_call, offered/accepted/arrived assignment, unresolved active request, returning/still-operating unit. End active staffing with reason and actor/time (preserve history); clear current driver linkage and availability/telemetry eligibility; preserve identity, organization, station, historical associations and receipts. Return idempotent confirmed readback. Notify affected responder using existing canonical notification pathway. Decide explicit restoration policy separately; no implicit revival.

Fence ordinary authenticated DELETE, reject reactivation/restaffing/transfer/dispatch and future reference creation for retired units in authoritative writers, including service-side automation and stale clients. Retain legitimate service-role cleanup policy only where history and fixture scope are proven. No change to patient-app lifecycle semantics, no new status enum without compatibility proof.

## Required focused verification
- Catalog grants, exact scope, denied anon/other-role/cross-org, conflicting or stationless ownership.
- Idle never-used and completed-run units can retire; existing requests, assignments, staff and audit links survive. Active run, offered/accepted/arrived, returning, pending unresolved links fail atomically.
- Retry idempotency, concurrent offer/staff/transfer vs retirement, stale legacy direct delete, telemetry and status updates cannot revive unit; unchanged normal dispatch and completion lifecycle.
- Readiness/discovery, patient app, Hospital embedded fleet, Requests assignment, Search, notifications, stats/counts; exact retired detail remains historical, active fleet and creation/dispatch excludes retired. Verify role-specific confirmation and retained history at five widths/two themes on local review before release.
- Follow CONTRIBUTING.md: change only relevant existing core pillars, no permanent fix migration, no Docker/reset, review exact SQL and targeted rollback tests before live install, verify linked catalog and zero test residue, sync generated artifacts to Console, retain clean 11-pillar history.

Gate remains closed until the reviewed receiver and safeguards are verified. No live deletion authorized by this audit.
