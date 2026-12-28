/** Read-only provider gate for the existing v1 Stripe Connect payout receiver.
 * Balance.livemode is authoritative (Account has no livemode field).
 * Never expose account identifiers or provider error details to the UI.
 */
export async function requireLivePayoutReadiness(stripe, connectedId) {
  if (typeof connectedId !== "string" || !/^acct_[A-Za-z0-9]+$/.test(connectedId)) {
    throw new Error("Payout account unavailable");
  }
  const [platform, connected, platformBalance, connectedBalance] = await Promise.all([
    stripe.accounts.retrieve(),
    stripe.accounts.retrieve(connectedId),
    stripe.balance.retrieve(),
    stripe.balance.retrieve({}, { stripeAccount: connectedId }),
  ]);
  if (!platform?.id || !/^acct_[A-Za-z0-9]+$/.test(platform.id) ||
      platform.id === connectedId || connected?.id !== connectedId ||
      platform.details_submitted !== true || platform.payouts_enabled !== true ||
      connected.details_submitted !== true || connected.payouts_enabled !== true ||
      platformBalance?.livemode !== true || connectedBalance?.livemode !== true) {
    throw new Error("Payout provider is not ready");
  }
  return connectedId;
}
