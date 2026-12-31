# Patient App routing release configuration

## Incident — 2026-12-31

The deployed App rendered a straight line where a road route was expected. Google displays the map on web/Android; Mapbox Directions supplies geometry and duration. The patient web deployment `dpl_6TCFakRET2Xhkj1fKnr9qf3SyZYW` was a CLI prebuilt static deployment, created 2026-12-30 15:59:50 UTC. Its actual served JS has both Mapbox config fields empty. The Android production runtime 1.0.8 manifest (2026-12-30 16:01:09 UTC) and older iOS production runtime 1.0.8 manifest (2026-07-22 01:59:11 UTC) also omit the public token. The current December Android release was reported as 1.0.8.62. Do not attribute the first omission to one specific earlier OTA until the archived update manifests are inspected.

The Windows App workspace still contains the valid public token. The Vercel production `EXPO_PUBLIC_MAPBOX_ACCESS_TOKEN` has existed since May and matches the Windows value; changing or rotating it is unnecessary. A bounded public-road test from Windows returned HTTP 200 for both profiles: 163 driving coordinates and 167 driving-traffic coordinates. Thus the current release artifacts lacked the working configuration; the provider and map renderer were not the cause.

Current web route-service behavior: primary Mapbox driving, web timeout 4.5 seconds, direct OSRM disabled in web runtime, two-point fallback after failure. Preserve the distinction between a genuine road route and this approximate fallback. The traffic profile and traffic-colored map are distinct features; restoring the token must not silently change routing policy. The existing Google/Mapbox policy, patient flow, payment rules and shared backend remain unchanged by this repair.

## Release gates — all App platforms

1. Confirm the exact live App revision, runtime/channel and intended platform; preserve the previous update/deployment for rollback. Do not export older App source accidentally. Verify the OTA version in source matches the intended displayed version.
2. **Choose the environment, not the branch name.** For production EAS Update, use the production EAS environment explicitly: `--environment production`. SDK 54 can otherwise read the publishing machine's local environment. A local .env file and a Vercel/EAS dashboard entry are not proof that an export received the variable. Use only the matching authorized environment for staging and preview.
3. Required routing public configuration: `EXPO_PUBLIC_MAPBOX_ACCESS_TOKEN` (a public Mapbox `pk.` token, not an `sk.` secret), accepted legacy alias `MAPBOX_ACCESS_TOKEN`, and the Google Maps key for the applicable platform. The canonical Expo config must embed the same nonempty Mapbox value in both extra fields. Confirm Supabase URL and public anon key, Stripe publishable key when payments are enabled, intended feature flags and callback URLs, and no service-role/private credentials in the client. Check presence/identity without printing values.
4. **Fail closed before shipping.** Resolve the Expo public config in the exact selected environment, not from a different .env file. In Windows PowerShell, a safe manual gate is:

   ```powershell
   $cfg = (npx expo config --type public --json | Out-String) | ConvertFrom-Json
   $token = $cfg.extra.EXPO_PUBLIC_MAPBOX_ACCESS_TOKEN
   if ($token -isnot [string] -or $token -notmatch '^pk\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$' -or $cfg.extra.MAPBOX_ACCESS_TOKEN -ne $token) {
     throw 'Release blocked: missing or invalid public Mapbox routing token.'
   }
   'Mapbox release configuration: PASS'
   ```

   Do not echo the config or token. Execute the gate under the environment used for export. The successful local result must also be followed by actual exported-bundle/manifest verification.
5. Verify the exact candidate's effective route provider, source and geometry on a fixed pair of public-road coordinates. The route should follow roads, have more than two points on a nontrivial road fixture, and contain honest distance/ETA; a straight approximation must not be accepted as successful navigation. Test the fallback and retry paths without creating any real emergency, booking, payment or dispatch.
6. Publish only the approved platform/runtime. When correcting this JS/config defect, **EAS Update, not EAS Build**: compatible Android runtime 1.0.8 can receive an OTA, and a compatible iOS release can receive its separately authorized OTA. Do not create a new APK/AAB/IPA solely for this repair. Never publish to unapproved iOS or older runtimes; keep native-resource compatibility and service-role leak gates.
7. Web is an independent build. Vercel's production environment must actually be included in the export. A locally prebuilt static deployment does not magically receive the dashboard variables after its JavaScript was built. Re-export with exact production configuration, stage and verify it before promotion.
8. Re-read deployed web JS and the EAS manifest for the intended channel/platform/runtime. Confirm the token is present (without revealing it) and the expected public project and flags match; then review the real UI from the existing installed build or declared test device. Record source SHA, OTA group/update ID, timestamp, environment name, target, pass/fail results and rollback ID in the release ledger. If an artifact lacks a mandatory value, do not call the release verified.

Official references: [Expo Update environment usage](https://docs.expo.dev/eas/environment-variables/usage/), [Expo Update debugging](https://docs.expo.dev/eas-update/debug/), [Mapbox Directions API](https://docs.mapbox.com/api/navigation/directions/).

## December release audit (current evidence)

- 1.0.8.60: December 29 evening PT, login guidance and active-trip location continuity; original release receipt is not yet re-read.
- 1.0.8.61: December 30 morning PT, verified card recipient and fee retention, source commit 57efcfee.
- 1.0.8.62: December 30 08:01 PT Android production manifest; typed bed cash quotes and delayed approvals, source commit 51070741. The checked-in OTA_BUILD remained 61 despite the release label 62, a separate version-ledger inconsistency. The current Android manifest lacks both routing-token fields. Latest iOS manifest predates December and lacks both fields too. Historical EAS update metadata/manifest comparison requires authenticated Expo access; do not assert when the first omission occurred.
- Live web bundle includes the actual Windows Google Maps, Supabase URL/anon key and Stripe publishable key; Mapbox token missing. The deployed Vercel output was prebuilt, while its production Mapbox dashboard value matches the working Windows key.
- Windows local review-demo flag is true (review testing). The source checks the live staging channel before enabling static-code review sign-in; preserve that guard. Production export must explicitly keep review-demo disabled and use the intended service endpoints. Do not publish from raw local development env.

2026-12-31 repair: production app.config now blocks missing/invalid/secret Mapbox token; production EAS Build explicitly selects production environment; maintained OTA script requires explicit environment selection. Four dedicated release config tests, service-role and native marker OTA guards pass. Proposed next OTA display build 63 on runtime 1.0.8; no new store build. Actual historical manifests and web/native publication still pending authentication and exact release verification.

### Authenticated December update history (2026-12-31)

The Expo dashboard lists three Android production runtime 1.0.8 groups in December: .60 `cfbb5ec4-a4d0-408d-bed7-ecee5936de58`, .61 `014c7261-8195-4c37-aef6-5f29a0f0e815`, and .62 `d5185671-25cc-439e-8569-4433bc37ae52`. The .61 archived manifest was downloaded from that group and checked without printing credentials: both Mapbox fields and the Google extra are empty objects, not usable strings. The .62 public manifest has the same omission. The .60 archived manifest remains to be inspected. Expo lists no source commit on the examined .61 and .62 groups; record Git SHA at release alongside the update ID. An attempted Windows production export without explicit client-variable injection was blocked by the new guard. This is evidence the prior publishing workflow could silently omit config; do not bypass the guard. The separate sanitized export uses an explicit public-client allowlist and disables review-demo and debug flags, rather than exporting the local service-role credential or raw development environment.

The .60 archive (Dec 29 22:17 PT) was subsequently examined: it too has empty Mapbox primary, legacy and Google extra fields. All three December production OTA groups show the same missing routing configuration; all three list Commit None. The native Google SDK key may still have been compiled into the installed native binary, so the missing extra alone does not establish a Google failure. The web candidate .63 exported successfully with the explicit public-client allowlist and production debug/review flags disabled.

### Verified web production repair

- 2026-12-31: source `401fdfa6f2bff870422270be162e0c7bfc021e8d`, Vercel deployment `dpl_F3LcVurgS2B9bNXQUy2M9Zj5up8B` READY and assigned to `app.ivisit.ng`. Fresh Git build used the existing production environment, no provider or key rotation. Rollback deployment `dpl_6TCFakRET2Xhkj1fKnr9qf3SyZYW` remains retained (known routing defect).
- The live bundle `index-76a82e8522a330a7d270db2ca765940f.js` contains the expected Mapbox public token twice plus matching Google, Supabase URL/anon and Stripe publishable keys. No configured private credentials found. Public-road fixture returned Mapbox Ok, 185 route coordinates, 3606 m and 1052 s; real UI hospital route preview displayed a red road-following polyline (25 km vs earlier 18.4 km approximation). No emergency, booking, dispatch or payment submitted.
- Android production OTA remains pending Expo CLI device pairing, then production environment verification, export and manifest verification. iOS and backend untouched.

### Verified Android production OTA

- 2026-12-31 22:01:39 UTC: Android-only production channel/branch, app runtime `1.0.8`, display build `1.0.8.63`. Source `7c641aa0ab0ce3d0f93560d7ebaecf66253fa402`; all tracked files clean at publication, existing untracked `.tmp/` audit artifacts explain the CLI dirty marker. Update group `dbca2250-bc64-4b6f-9896-421c93dc0aeb`, Android update `01a2ce1f-7d0f-762d-8e3d-9deeec030873`. Prior rollback group `d5185671-25cc-439e-8569-4433bc37ae52` retains the known routing defect.
- Exported through Expo production environment with `EXPO_NO_DOTENV=1`, review-demo and debug false; production Mapbox primary and legacy, Google, Supabase and Stripe values verified against expected public keys, Supabase alternate key identical to anon. No forbidden private key found in the Android HBC. Mapbox is read dynamically from the Expo manifest, so absent literal in HBC is expected. HBC SHA-256 `621b909ba0cc5564b13f1a180d6eb1924d2f41610918f40c685ca6fe1172b2a4`. Marker density guard passed; no native dependency, resource or runtime changes.
- Published exact pre-exported artifact via `eas update --channel production --platform android --environment production --skip-bundler --input-dir <verified-export>`; upload reused existing assets. Public production Android manifest HTTP 200 (Expo protocol 1 multipart), exact update ID/runtime and launch asset SHA match. Both Mapbox fields and Google extra match expected values. Web real route already confirmed; final physical Android route check remains for installed tester. iOS untouched; no new APK/AAB/IPA and no shared backend changes.
