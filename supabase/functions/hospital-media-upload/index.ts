import { createServiceClient } from "../_shared/supabase/clients.ts";
import { getEnv } from "../_shared/env/env.ts";
import { corsHeaders, jsonResponse } from "../_shared/http/cors.ts";
import { detectPhoto, isAuthorizedManager, objectPathFor, PhotoInputError, readPhotoForm, UUID } from "./contract.ts";

const headers = {
  ...corsHeaders,
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Cache-Control": "no-store",
};
const reply = (body: unknown, status = 200) => jsonResponse(body, { status, headers });
const denied = () => reply({ error: "You do not manage this hospital." }, 403);
const conflict = () => reply({ error: "Photo changed. Refresh and try again." }, 409);

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers });
  if (req.method !== "POST") return reply({ error: "Method not allowed." }, 405);
  const authorization = req.headers.get("authorization") || "";
  const token = /^Bearer (\S+)$/i.exec(authorization)?.[1];
  if (!token) return reply({ error: "Authentication required." }, 401);
  try {
    // Validate the actual token with Auth. Neither a client-supplied actor nor
    // a service-role JWT alone can impersonate an authorized user.
    const supabase = createServiceClient();
    const { data: authData, error: authError } = await supabase.auth.getUser(token);
    if (authError || !authData.user) return reply({ error: "Authentication required." }, 401);
    const { data: actor, error: actorError } = await supabase.from("profiles")
      .select("role,organization_id").eq("id", authData.user.id).maybeSingle();
    if (actorError) throw actorError;
    if (!actor || !["admin", "org_admin"].includes(actor.role)) return denied();

    const form = await readPhotoForm(req);
    const hospitalId = form.get("hospital_id");
    const expected = form.get("expected_image");
    const photo = form.get("photo");
    if (typeof hospitalId !== "string" || !UUID.test(hospitalId) ||
        typeof expected !== "string" || expected.length > 8192 ||
        !(photo instanceof File) || photo.size < 1)
      return reply({ error: "Choose a photo and reload the hospital." }, 400);
    const expectedImage = expected === "" ? null : expected;
    const { data: hospital, error: hospitalError } = await supabase.from("hospitals")
      .select("id,organization_id,image").eq("id", hospitalId).maybeSingle();
    if (hospitalError) throw hospitalError;
    if (!isAuthorizedManager(actor, hospital)) return denied();

    const bytes = new Uint8Array(await photo.arrayBuffer());
    const { mime, ext } = detectPhoto(bytes, photo.type);
    const digest = Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", bytes)))
      .map((byte) => byte.toString(16).padStart(2, "0")).join("");
    const objectPath = objectPathFor(hospitalId, digest, ext);
    const supabaseUrl = getEnv("SUPABASE_URL", "EXPO_PUBLIC_SUPABASE_URL").replace(/\/$/, "");
    // Clients supply neither URL nor path. The hospital namespace is writable
    // by the service role only, not by a departing uploader's personal account.
    const remoteUrl = `${supabaseUrl}/storage/v1/object/public/images/${objectPath}`;
    // A fresh activation version bypasses cached redirects, including A→B→A.
    const canonical = new URL(`${supabaseUrl}/functions/v1/hospital-media`);
    canonical.searchParams.set("hospital_id", hospitalId);
    canonical.searchParams.set("v", crypto.randomUUID());

    // Reject stale requests before storage upload unless the currently active
    // image has the same immutable content. The RPC checks again under lock.
    if ((hospital!.image || null) !== expectedImage) {
      const { data: active, error: lookupErr } = await supabase.from("hospital_media")
        .select("remote_url,source_type").eq("hospital_id", hospitalId)
        .eq("media_role", "hero").eq("is_primary", true).eq("status", "active").maybeSingle();
      if (lookupErr) throw lookupErr;
      if (active?.source_type !== "hospital_upload" || active.remote_url !== remoteUrl)
        return conflict();
    }
    const { error: uploadError } = await supabase.storage.from("images")
      .upload(objectPath, bytes, { contentType: mime, cacheControl: "31536000", upsert: false });
    if (uploadError) {
      // If a retry or same-content concurrent upload already created the
      // immutable object, confirm exact key + metadata; don't overwrite it.
      const folder = objectPath.slice(0, objectPath.lastIndexOf("/"));
      const filename = objectPath.slice(objectPath.lastIndexOf("/") + 1);
      const { data: objects, error: listError } = await supabase.storage.from("images")
        .list(folder, { search: filename, limit: 10 });
      const exists = objects?.some((object) => object.name === filename &&
        Number(object.metadata?.size) === bytes.length && object.metadata?.mimetype === mime);
      if (listError || !exists) return reply({ error: "Photo upload did not complete. Try again." }, 503);
    }
    const { data, error } = await supabase.rpc("activate_hospital_hero_upload", {
      p_actor_id: authData.user.id,
      p_hospital_id: hospitalId,
      p_expected_image: expectedImage,
      p_object_path: objectPath,
      p_remote_url: remoteUrl,
      p_canonical_image: canonical.toString(),
      p_mime_type: mime,
      p_byte_size: bytes.length,
    });
    if (error) {
      if (error.code === "42501") return denied();
      if (error.code === "40001") return conflict();
      // Do not delete the uploaded object on an uncertain/failed RPC: a
      // committed concurrent retry could reference it. Prior hero stays intact
      // if the DB transaction fails. Janitor can later inventory orphans.
      return reply({ error: "Photo could not be saved. Try again." }, 503);
    }
    return reply(data);
  } catch (error) {
    if (error instanceof PhotoInputError) return reply({ error: error.message }, error.status);
    return reply({ error: "Photo could not be saved. Try again." }, 503);
  }
});
