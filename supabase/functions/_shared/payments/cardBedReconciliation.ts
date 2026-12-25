import type Stripe from "https://esm.sh/stripe@12.0.0?target=deno";
import { createServiceClient } from "../supabase/clients.ts";
import { reconcileHeldCard } from "./cardBedReconciliation.mjs";

type Admin = ReturnType<typeof createServiceClient>;
type JsonObject = Record<string, unknown>;
const assertObject = (value: unknown): JsonObject => {
  if (!value || typeof value !== "object" || Array.isArray(value)) throw new Error("Invalid reconciliation RPC response");
  return value as JsonObject;
};
export const reconcileCardBed = async (admin: Admin, stripe: Stripe, intentId: string) => {
  const claim = async (pi: string) => {
    const { data, error } = await admin.rpc("claim_card_bed_reconciliation", { pi });
    if (error) throw new Error("Could not claim bed reconciliation: " + error.message);
    return assertObject(data);
  };
  const complete = async (pi: string, provider: Stripe.PaymentIntent) => {
    const { data, error } = await admin.rpc("complete_card_payment", {
      p_payment_intent_id: pi, p_provider_response: provider,
      // Use existing canonical stored fee; cancelled requests must never distribute funds.
      p_fee_amount: null
    });
    if (error) throw new Error("Could not verify card settlement: " + error.message);
    return assertObject(data);
  };
  const release = async (pi: string, proof: Stripe.PaymentIntent | Stripe.Refund) => {
    const { data, error } = await admin.rpc("release_cancelled_card_bed_hold", { pi, proof });
    if (error || data !== true) throw new Error("Could not release card bed hold: " + (error?.message || "unconfirmed"));
  };
  return await reconcileHeldCard({stripe, db:{claim,complete,release}, intentId});
};

