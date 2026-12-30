import type { createServiceClient } from "../supabase/clients.ts";
import type { createStripeClient } from "./stripe.ts";

// Never accept an account ID from the client. An ambiguous destination fails closed.
export async function readyCardDestination(
  db: ReturnType<typeof createServiceClient>,
  stripe: ReturnType<typeof createStripeClient>,
  hospitalId: string,
  organizationId: string,
): Promise<string | null> {
  if (!hospitalId || !organizationId) return null;
  try {
    const { data: hospital, error: facilityError } = await db.from("hospitals")
      .select("organization_id").eq("id", hospitalId).is("retired_at", null).maybeSingle();
    if (facilityError || hospital?.organization_id !== organizationId) return null;
    const { data: org, error } = await db.from("organizations")
      .select("stripe_account_id").eq("id", organizationId)
      .eq("is_active", true).eq("verification_status", "verified").maybeSingle();
    const id = org?.stripe_account_id;
    if (error || typeof id !== "string" || !/^acct_[a-zA-Z0-9]+$/.test(id)) return null;
    const { data: owner, error: duplicate } = await db.from("organizations")
      .select("id").eq("stripe_account_id", id).maybeSingle();
    if (duplicate || owner?.id !== organizationId) return null;

    const account = await stripe.accounts.retrieve(id);
    return cardAccountReady(account, id) ? id : null;
  } catch {
    return null;
  }
}

export function cardAccountReady(account: {
  id: string; deleted?: boolean; charges_enabled?: boolean; details_submitted?: boolean;
  requirements?: { disabled_reason?: string | null } | null;
  capabilities?: { transfers?: string; card_payments?: string } | null;
}, id: string) {
    if (account.id !== id || account.deleted || account.charges_enabled !== true ||
        account.details_submitted !== true || account.requirements?.disabled_reason ||
        account.capabilities?.transfers !== "active" ||
        (account.capabilities.card_payments != null && account.capabilities.card_payments !== "active")) return false;
    return true;
}
