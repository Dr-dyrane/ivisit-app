import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { jsonResponse, optionsResponse } from "../../_shared/http/cors.ts";
import { isOptionsRequest } from "../../_shared/http/request.ts";
import { ensurePatientCustomerId } from "../../_shared/payments/customers.ts";
import {
  getEmergencyPaymentIntent,
  loadEmergencyPaymentContext,
  paymentErrorMessage,
} from "../../_shared/payments/emergencyPaymentIntent.ts";
import { createStripeClient } from "../../_shared/payments/stripe.ts";
import { requireAuthenticatedUser } from "../../_shared/supabase/auth.ts";
import { createServiceClient } from "../../_shared/supabase/clients.ts";

serve(async (req) => {
  if (isOptionsRequest(req)) {
    return optionsResponse();
  }

  try {
    const { user } = await requireAuthenticatedUser(req);
    const body = await req.json();
    if (!body || typeof body !== "object" || Array.isArray(body)) {
      throw new Error("Invalid payment request body");
    }

    // The finance pillar deliberately excludes top-up payments from settlement.
    // Do not create a chargeable intent until an authorized wallet-credit
    // receiver can settle it exactly once for the intended wallet owner.
    if (body.is_top_up === true) {
      return jsonResponse(
        {
          error: "Wallet top-up is temporarily unavailable",
          code: "wallet_top_up_unavailable",
        },
        { status: 503 },
      );
    }

    const supabaseAdmin = createServiceClient();
    const stripe = createStripeClient();

    const context = await loadEmergencyPaymentContext(
      supabaseAdmin,
      user.id,
      body.emergency_request_id,
    );
    const { data: organization, error: organizationError } = await supabaseAdmin
      .from("organizations")
      .select("id, stripe_account_id, ivisit_fee_percentage")
      .eq("id", context.payment.organization_id)
      .maybeSingle();

    if (organizationError) {
      throw new Error(
        `Could not load payment organization: ${paymentErrorMessage(organizationError)}`,
      );
    }
    if (!organization) {
      throw new Error("Canonical payment organization not found");
    }

    const customerId = await ensurePatientCustomerId({
      supabaseAdmin,
      stripe,
      userId: user.id,
      userEmail: user.email,
    });
    const configuredFeePercentage = Number(organization.ivisit_fee_percentage);
    const feePercentage = Number.isFinite(configuredFeePercentage) &&
        configuredFeePercentage >= 0
      ? configuredFeePercentage
      : 2.5;
    const stripeAccountId = typeof organization.stripe_account_id === "string" &&
        organization.stripe_account_id.trim()
      ? organization.stripe_account_id
      : null;
    const paymentIntent = await getEmergencyPaymentIntent({
      supabaseAdmin,
      stripe,
      context,
      customerId,
      stripeAccountId,
      feePercentage,
    });

    return jsonResponse(
      {
        clientSecret: paymentIntent.client_secret,
        paymentIntentId: paymentIntent.id,
        paymentId: context.payment.id,
        customerId,
      },
      { status: 200 },
    );
  } catch (error) {
    const message = paymentErrorMessage(error);
    console.error("Edge Function Error:", message);
    return jsonResponse({ error: message }, { status: 400 });
  }
});
