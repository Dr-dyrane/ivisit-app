# Hospital retirement source consolidation ? 2026-12-27

## Scope and rationale

Founder-approved closure item 8. This is source-only housekeeping of the original Hospital C/D block in `20260219010000_core_rpcs.sql`, not a change to the retirement contract. See `supabase/docs/CONTRIBUTING.md` and the retirement kernel history (`2192633e`, `6e769c26`). Superseded approval and indirect-fence definitions are removed; the final bodies are unchanged. The four final blocker receiver layers (`base`, `indirect`, `normalized`, and the outer receiver) retain distinct identities, original bodies and grants. They are declared using their eventual names rather than introduced then renamed. The indirect trigger installation remains unchanged and is performed after the final fence definition. The legacy deny-replacement chronology for `delete_hospital_by_admin` stays intact. Historical proposals are retained.

## Native clean replay receipt

Compared pre-change `7e6babd6` and this candidate's complete Hospital C/D block on separate new disposable PostgreSQL 17.9 clusters. Used the existing native narrow fixture; the same runner and historical claim-definition donor were used for both revisions. No production writes, no Docker, no permanent migration, no timeline repair.

Replay procedure: copy the updated `hospital_cd_joint_narrow_native.mjs` to both checkout directories (fixture only), preserving each revision's pillar contents. Use matching checkout EOL policy for both. Obtain the existing historical claim receipt from `7ecc10b1:supabase/docs/HOSPITAL_CREATE_LIVE_CATALOG_CLAIM.json` as UTF-8, set `RETIREMENT_PG_CLAIM_DONOR` to its path. For each checkout set `RETIREMENT_PG_TOOL_DIR` to the existing embedded PostgreSQL/pg dependencies, `RETIREMENT_PG_DB_DIR` to a different new cluster directory, and `RETIREMENT_PG_CATALOG_OUT` to a different output JSON path. Run from repo root:

```sh
node supabase/tests/scripts/hospital_cd_joint_narrow_native.mjs --canonical --retirement-only
node supabase/tests/scripts/compare_hospital_retirement_catalogs.mjs BEFORE.json AFTER.json
```

Both behavioral suites passed: platform queue; shared Create-to-Retire own/foreign authority, pending offline, typed queue, idempotent token, retained private evidence, retired identity unavailable/non-resurrectable; indirect/discovery kernel with concurrent committed visit, ambiguous payment, role, approval, marker, retry, service direct writer/reopen/delete, queue removal.

Exact deep equality of all exported catalog records, including signatures, full `pg_get_functiondef`, owners, ACLs, noninternal triggers/enabled state, policies, relation grants/RLS, attributes/defaults, constraints and indexes. Counts: 38 functions, 30 triggers, 2 policies, 81 relations, 547 attributes, 150 constraints, 54 indexes. Both serialized reports SHA-256 `7ec06b0df34d95d136e654f108356bd6a9c692ffdc31911d990922446ca4cd3d`.

## Boundaries

This proves exact equality of the targeted clean-replay catalog and existing behavioral suite, not full Supabase bootstrap parity. The existing native fixture has explicit auth/storage/geometry substitutes and does not exercise unrelated later core blocks. The source-only change does not install anything live or constitute a new backend authority. Keep the Console mirror aligned to the integrated canonical candidate and run the ordinary shared-contract checks before release. No live SQL is needed to make this cleanup effective on an already-equivalent installed catalog.
