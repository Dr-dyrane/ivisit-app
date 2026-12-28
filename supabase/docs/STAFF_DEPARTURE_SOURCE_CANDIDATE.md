# Scoped organization staff departure — candidate, 2026-12-27

This completes an identified contract gap, not an account-deletion feature. Original
doctor identity continuity is documented in 62117630, 1b3226f2 and ecdac8ee; the
current Console gates doctor retirement rather than calling delete_user_by_admin.
The new receiver is a source-only proposal; do not expose it in Console or deploy
until integrated proof against the full schema and role fixtures.

- Existing profile UUID, Auth login and patient records survive; linked doctor
  UUID, facility and historical visits survive. Ordinary profile edits remain.
  The existing role-derived display ID trigger may change the display label;
  audit retains the previous label. No new entity/table or permanent migration.
- Only platform admin or same-organization org_admin may depart provider,
  dispatcher or viewer. Expected organization and profile updated_at required;
  an administrator cannot depart themselves or another elevated role.
- Active staffing, assigned ambulance, offers, assigned nonterminal emergency,
  upcoming/in-progress visits, active doctor assignments, current patient count,
  or available shifts yesterday or later block departure until resolved through
  existing assignment/schedule workflows. Yesterday is a conservative boundary
  for timezone/overnight coverage; do not silently cancel clinical obligations.
- Current profile role becomes patient, organization/provider/ambulance fields
  detach. Existing clinician row is off-duty and cannot become dispatchable.
  The retained history identity is not fresh work authority. RLS and selected
  chat and care RPCs distinguish personal patient access from former work.
- Existing organization admin and platform admin retain authorized visit history.
  Former staff cannot reattach under the generic update receiver. Rehire/transfer
  and elevated-admin succession are distinct future decisions.
- Trigger fences lock the existing doctor/profile rows used by current assignment
  writers, reject active new assignments, and leave terminal history intact.
  Account erasure/privacy escalation remains a separate intentional policy;
  this receiver must never call delete_user_by_admin or delete auth.users.

## Verification

Run `node supabase/tests/scripts/staff_departure_narrow.mjs` with
`PGLITE_TOOL_DIR` pointing to existing tooling containing @electric-sql/pglite.
Synthetic fixture validates exact extracted receiver/RLS helper bodies, scope,
stale revision, active visit block, retained IDs and own patient access, revoked
professional visit and consult access, current org admin history access, reactivation
fence, and history deletion guard. It does not test PostGIS, full pillar bootstrap,
all storage/realtime/RPC authority surfaces, or concurrent production transaction
scheduling. Release requires that wider proof, integration with current Console
gate and patient app rehydration, and the project's approved temporary migration,
pillar source edit and timeline repair process. No live action was taken.
