# Organization payout provider-readiness candidate

Base: f27600d9. No schema, migration, new Edge endpoint, keys, live configuration, or deployment.
The existing create-payout Edge now accepts authenticated org-admin-only
action readiness, a no-write check against the organization account identity
and fresh Stripe platform + connected account payout enablement/details.
Both balance reads must report livemode true. A sandbox or incomplete provider
cannot reserve a real organization wallet. The receipt is scoped to actor and
organization, timestamped, and contains no provider account ID.
Every organization withdrawal repeats this check before the existing reserve
RPC. A changed reserved destination is not sent; the existing pending
reconciliation semantics apply, including the stable request ID. Existing
platform standalone payout contract is not expanded. This preserves the v1
integration and canonical signed webhook settlement. Provider readiness is not
a guarantee of balance, bank settlement or later state; an actual bank payout
was not attempted. Await an authenticated read-only deployed readiness check for
each real connected organization and coordinated Console promotion. The mock
test exercises role/scope, provider revocation, mismatched identity, test mode,
concurrent failed calls, account reassignment, and timeout.
