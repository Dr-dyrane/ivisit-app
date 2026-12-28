# Evidence attachment/delete race — native proof

Exact candidate append RPC and Storage policy, PostgreSQL 17.12 native loopback, separate authenticated connections. The original policy failed twice: append-first allowed a waiting delete to remove the object after the evidence record committed (objects=0, docs=1).

Correction: application-owned, path-scoped DELETE policy helper takes the object row lock and rechecks evidence in a fresh READ COMMITTED snapshot. All three canonical evidence writers take a shared object lock. No new tables or Storage triggers, no permanent migration version, no live DDL.

Updated proof: delete-first rejects the subsequent attachment; append-first denies the waiting delete and retains both record and object; ordinary unsubmitted cleanup still works; cross-user cleanup/helper denied, non-READ-COMMITTED cleanup fails closed, submitted object deletion denied. Shared-contract guard: 17 passed.

Reproduce using existing embedded-postgres/pg tooling, new disposable cluster, and node supabase/tests/scripts/evidence_native_delete_race.mjs. This proves PostgreSQL metadata/authorization behavior, not hosted Storage HTTP or bytes. The deployed Storage version and real byte deletion order must still be verified with isolated fixtures before calling the transport gate passed.
