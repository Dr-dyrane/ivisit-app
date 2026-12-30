import { readyCardDestination } from "../../_shared/payments/cardRecipient.ts";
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
    const { user, supabaseClient } = await requireAuthenticatedUser(req);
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

    if (body.action === "check_card_eligibility") {
      if (typeof body.hospital_id !== "string" || !body.hospital_id) return jsonResponse({ eligible: false });
      // Visibility is checked under the requesting user's RLS first.
      const { data: visible, error } = await supabaseClient.from("hospitals")
        .select("organization_id").eq("id", body.hospital_id).maybeSingle();
      const eligible = !error && !!visible?.organization_id &&
        !!await readyCardDestination(supabaseAdmin, stripe, body.hospital_id, visible.organization_id);
      return jsonResponse({ eligible });
    }

    const context = await loadEmergencyPaymentContext(
      supabaseAdmin,
      user.id,
      body.emergency_request_id,
    );
    const stripeAccountId = await readyCardDestination(
      supabaseAdmin, stripe, context.request.hospital_id, context.payment.organization_id,
    );
    if (!stripeAccountId) {
      return jsonResponse({ code: "card_recipient_unavailable",
        error: "Card payment is unavailable for this hospital." }, { status: 409 });
    }

    const customerId = await ensurePatientCustomerId({
      supabaseAdmin,
      stripe,
      userId: user.id,
      userEmail: user.email,
    });
    const paymentIntent = await getEmergencyPaymentIntent({
      supabaseAdmin,
      stripe,
      context,
      customerId,
      stripeAccountId,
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
