import { getBooleanEnv, getEnv } from "../_shared/env/env.ts";
import {
  fetchGoogleProviderPhotoByNameUrl,
  fetchGoogleProviderPhotoUrl,
} from "../_shared/domain/providers/googlePlaces.ts";
import { corsHeaders, jsonResponse } from "../_shared/http/cors.ts";
import { isMethod, isOptionsRequest } from "../_shared/http/request.ts";
import { createServiceClient } from "../_shared/supabase/clients.ts";
import { absoluteMediaUrl, orderedHeroMedia, preferredNonProviderImage } from "./selection.ts";

const mediaCorsHeaders = {
  ...corsHeaders,
  "Access-Control-Allow-Methods": "GET, HEAD, OPTIONS",
};

const FALLBACK_IMAGES = [
  "https://images.unsplash.com/photo-1587351021759-3e566b6af7cc?auto=format&fit=crop&w=1200&q=80",
  "https://images.unsplash.com/photo-1632833239869-a37e3a5806d2?auto=format&fit=crop&w=1200&q=80",
  "https://images.unsplash.com/photo-1551190822-a9333d879b1f?auto=format&fit=crop&w=1200&q=80",
  "https://images.unsplash.com/photo-1559757148-5c350d0d3c56?auto=format&fit=crop&w=1200&q=80",
];

const toText = (value: unknown, fallback = "") =>
  typeof value === "string" && value.trim().length > 0 ? value.trim() : fallback;

const isAbsoluteUrl = (value: string) => /^https?:\/\//i.test(value);

const hashSeed = (seed: string) => {
  let hash = 0;
  for (let index = 0; index < seed.length; index += 1) {
    hash = (hash << 5) - hash + seed.charCodeAt(index);
    hash |= 0;
  }
  return Math.abs(hash);
};

const pickFallback = (seed: string) =>
  FALLBACK_IMAGES[hashSeed(seed || "hospital") % FALLBACK_IMAGES.length];

Deno.serve(async (req) => {
  if (isOptionsRequest(req)) {
    return new Response("ok", { headers: mediaCorsHeaders });
  }

  if (!isMethod(req, "GET") && !isMethod(req, "HEAD")) {
    return jsonResponse(
      { error: "Method not allowed" },
      { status: 405, headers: mediaCorsHeaders },
    );
  }

  try {
    const url = new URL(req.url);
    const hospitalId = toText(url.searchParams.get("hospital_id"));
    const placeId = toText(url.searchParams.get("place_id"));
    if (!hospitalId && !placeId) {
      return jsonResponse(
        { error: "hospital_id or place_id is required" },
        { status: 400, headers: mediaCorsHeaders },
      );
    }

    const supabase = createServiceClient();

    let hospital: any = null;
    if (hospitalId) {
      const { data, error } = await supabase
        .from("hospitals")
        .select("id,name,place_id,image,image_source")
        .eq("id", hospitalId)
        .maybeSingle();
      if (error) throw error;
      hospital = data;
    } else {
      const { data, error } = await supabase
        .from("hospitals")
        .select("id,name,place_id,image,image_source")
        .eq("place_id", placeId)
        .maybeSingle();
      if (error) throw error;
      hospital = data;
    }

    const googlePlacesEnabled = getBooleanEnv(false, "ENABLE_GOOGLE_PLACES", "EXPO_PUBLIC_ENABLE_GOOGLE_PLACES");
    const googleApiKey = googlePlacesEnabled
      ? getEnv(
          "GOOGLE_MAPS_API_KEY",
          "EXPO_PUBLIC_GOOGLE_MAPS_API_KEY",
          "GOOGLE_MAPS_ANDROID_API_KEY",
        )
      : "";
    if (!hospital?.id) {
      const providerPhotoUrl =
        placeId && googleApiKey
          ? await fetchGoogleProviderPhotoUrl({ placeId, apiKey: googleApiKey })
          : "";
      const fallbackUrl =
        providerPhotoUrl && isAbsoluteUrl(providerPhotoUrl)
          ? providerPhotoUrl
          : pickFallback(toText(placeId, "hospital"));
      return new Response(null, {
        status: 302,
        headers: {
          ...mediaCorsHeaders,
          Location: fallbackUrl,
          "Cache-Control": "no-store",
        },
      });
    }

    const { data: mediaRows, error: mediaError } = await supabase
      .from("hospital_media")
      .select("remote_url,source_type,status,is_primary,confidence,provider_photo_ref,metadata,media_role")
      .eq("hospital_id", hospital.id)
      .eq("media_role", "hero")
      .eq("status", "active")
      .order("is_primary", { ascending: false })
      .order("confidence", { ascending: false });

    if (mediaError) throw mediaError;
    const candidates = orderedHeroMedia(mediaRows || []);
    const preferred = preferredNonProviderImage(candidates, hospital);
    let imageUrl = preferred;

    if (!imageUrl) {
      const providerMedia = candidates.find((row) => row.source_type === "provider_photo");
      const providerPhotoName =
        toText(providerMedia?.metadata?.google_photo_name) ||
        toText(providerMedia?.provider_photo_ref);
      let providerPhotoUrl = "";
      if (providerPhotoName && googleApiKey) {
        providerPhotoUrl = await fetchGoogleProviderPhotoByNameUrl({
          photoName: providerPhotoName,
          apiKey: googleApiKey,
        });
      }
      if (!providerPhotoUrl && hospital?.place_id && googleApiKey) {
        providerPhotoUrl = await fetchGoogleProviderPhotoUrl({
          placeId: hospital.place_id,
          apiKey: googleApiKey,
        });
      }
      imageUrl =
        absoluteMediaUrl(providerPhotoUrl) ||
        absoluteMediaUrl(providerMedia?.remote_url) ||
        candidates.map((row) => absoluteMediaUrl(row.remote_url)).find(Boolean) ||
        absoluteMediaUrl(hospital?.image) ||
        pickFallback(toText(hospital?.place_id, toText(hospital?.id, hospital?.name || "hospital")));
    }

    return new Response(null, {
      status: 302,
      headers: {
        ...mediaCorsHeaders,
        Location: imageUrl,
        // Stable legacy/place_id links must not cache a former hero. The
        // versioned canonical upload URL is refreshed with the hospital record.
        // Storage objects themselves are content-addressed and immutable.
        "Cache-Control": "no-store",
      },
    });
  } catch (error) {
    const message = error instanceof Error ? error.message : "Unknown error";
    return jsonResponse({ error: message }, { status: 500, headers: mediaCorsHeaders });
  }
});
