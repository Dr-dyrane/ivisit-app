import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { jsonResponse, optionsResponse } from "../../_shared/http/cors.ts";
import { isOptionsRequest } from "../../_shared/http/request.ts";
import { createStripeClient } from "../../_shared/payments/stripe.ts";
import { requireAuthenticatedUser } from "../../_shared/supabase/auth.ts";
import { createServiceClient } from "../../_shared/supabase/clients.ts";
import { requireLivePayoutReadiness } from "./readiness.mjs";

serve(async (req) => {
  if (isOptionsRequest(req)) {
    return optionsResponse();
  }

  try {
    const { supabaseClient, user } = await requireAuthenticatedUser(req);

    const { data: profile, error: profileError } = await supabaseClient
      .from("profiles")
      .select("role, organization_id")
      .eq("id", user.id)
      .single();

    if (profileError || !profile || (profile.role !== "org_admin" && profile.role !== "admin")) {
      throw new Error("Unauthorized: Only organization admins can request payouts");
    }

    const { amount, currency = "usd", organization_id, request_id, action, expected_actor_id } = await req.json();

    if (expected_actor_id !== undefined && expected_actor_id !== user.id) throw new Error("Payout session changed");
    if (profile.role === "org_admin") {
      if (!organization_id || profile.organization_id !== organization_id) {
        throw new Error("Unauthorized: You can only request payouts for your own organization");
      }
    }

    if (action !== undefined && action !== "readiness") throw new Error("Invalid payout action");
    if (action === "readiness" && profile.role !== "org_admin") throw new Error("Unauthorized payout readiness");
    const supabaseAdmin = createServiceClient();
    const stripe = createStripeClient();
    let verifiedAccount: string | null = null;
    if (organization_id) {
      if (typeof organization_id !== "string" || !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(organization_id)) {
        throw new Error("Invalid payout organization");
      }
      const { data: organization, error: organizationError } = await supabaseAdmin
        .from("organizations").select("id, stripe_account_id").eq("id", organization_id).single();
      if (organizationError || organization?.id !== organization_id) throw new Error("Payout account unavailable");
      try {
        verifiedAccount = await requireLivePayoutReadiness(stripe, organization.stripe_account_id);
      } catch {
        throw new Error("Payout provider is not ready");
      }
    }
    if (action === "readiness") {
      // Read-only and explicitly scoped. Platform standalone payouts are not exposed here.
      if (profile.role !== "org_admin" || !verifiedAccount) throw new Error("Unauthorized payout readiness");
      return jsonResponse({ success: true, ready: true, mode: "live", organizationId: organization_id,
        actorId: user.id, checkedAt: new Date().toISOString() }, { status: 200 });
    }

    const numericAmount = Number(amount);
    const amountInCents = Math.round(numericAmount * 100);
    if (typeof amount !== "number" || !Number.isFinite(numericAmount) ||
        numericAmount <= 0 || !Number.isSafeInteger(amountInCents) ||
        Math.abs(numericAmount * 100 - amountInCents) > 0.000001) {
      throw new Error("Invalid payout amount");
    }
    if (typeof currency !== "string" || currency.toLowerCase() !== "usd") {
      throw new Error("Unsupported payout currency");
    }

    let stripeAccountId: string | null = null;
    // Existing platform-admin standalone payout is intentionally not broadened here.
    // Organization payouts must establish durable wallet authority before Stripe.
    if (organization_id) {
      if (typeof request_id !== "string" ||
          !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(request_id)) {
        throw new Error("A stable payout request ID is required");
      }
      const normalizedRequestId = request_id.toLowerCase();
      const { data: reservation, error: reserveError } = await supabaseAdmin.rpc(
        "reserve_organization_payout", {
          p_actor_id: user.id,
          p_organization_id: organization_id,
          p_request_id: normalizedRequestId,
          p_amount: amountInCents / 100,
          p_currency: currency.toUpperCase(),
        },
      );
      if (reserveError || reservation?.success !== true) {
        throw new Error(reserveError?.message || "Payout reservation failed");
      }
      stripeAccountId = reservation.stripe_account_id;
      if (!stripeAccountId) throw new Error("Reserved payout account unavailable");
      if (!reservation.should_send) {
        return jsonResponse({
          success: true,
          requestId: normalizedRequestId,
          payoutId: reservation.payout_id,
          status: reservation.status,
          reconciliationRequired: reservation.status === "pending" && !reservation.payout_id,
        }, { status: 200 });
      }

      // Once reserved, any ambiguous provider/transport failure remains pending. Never release
      // funds on an API timeout or invent a newer request ID to bypass provider idempotency.
      try {
        // The reservation may have observed an account reassignment. Never send to an unchecked destination.
        if (stripeAccountId !== verifiedAccount) throw new Error("Payout destination changed");
        const payout = await stripe.payouts.create({
          amount: amountInCents,
          currency: currency.toLowerCase(),
          metadata: { ivisit_payout_request_id: normalizedRequestId },
        }, {
          stripeAccount: stripeAccountId,
          idempotencyKey: "ivisit:organization-payout:" + normalizedRequestId,
        });
        const { data: receipt, error: receiptError } = await supabaseAdmin.rpc(
          "apply_organization_payout_state", {
            p_request_id: normalizedRequestId,
            p_payout_id: payout.id,
            p_stripe_account_id: stripeAccountId,
            p_amount: payout.amount / 100,
            p_currency: payout.currency,
            // Bank completion/reversal is authoritative only after a signed event.
            p_state: "pending",
          },
        );
        if (receiptError || receipt?.success !== true) {
          throw new Error(receiptError?.message || "Could not bind payout receipt");
        }
        return jsonResponse({
          success: true, requestId: normalizedRequestId,
          payoutId: payout.id, status: receipt.status,
        }, { status: 200 });
      } catch (error) {
        // Return a truthful accepted-but-unconfirmed state. Reconcile with the same ID;
        // a subsequent request is not a substitute for resolving this reservation.
        console.error("Organization payout pending reconciliation:", normalizedRequestId);
        return jsonResponse({
          success: true, requestId: normalizedRequestId,
          payoutId: null, status: "pending", reconciliationRequired: true,
        }, { status: 202 });
      }
    }

    const payout = await stripe.payouts.create({
      amount: amountInCents,
      currency: currency.toLowerCase(),
    });
    console.log(`Payout created for ${stripeAccountId || "Platform"}: ${amount} ${currency}`);

    return jsonResponse(
      {
        success: true,
        payoutId: payout.id,
        status: payout.status,
      },
      { status: 200 },
    );
  } catch (error) {
    const message = error instanceof Error ? error.message : "Unknown error";
    console.error("Payout edge function error:", message);
    return jsonResponse({ error: message }, { status: 400 });
  }
});
