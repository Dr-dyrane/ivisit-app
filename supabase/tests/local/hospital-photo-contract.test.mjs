import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { detectPhoto, isAuthorizedManager, objectPathFor, readPhotoForm, MAX_PHOTO_BYTES } from "../../functions/hospital-media-upload/contract.ts";
import { absoluteMediaUrl, orderedHeroMedia, preferredNonProviderImage } from "../../functions/hospital-media/selection.ts";

const png = Uint8Array.from(Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+1mPIAAAAASUVORK5CYII=", "base64"));
const fixture = (source_type, remote_url, overrides = {}) => ({
  source_type, remote_url, media_role: "hero", status: "active", is_primary: true, ...overrides,
});

test("only admin or same-org org_admin can manage, not viewer/provider/dispatcher or null organization", () => {
  for (const role of ["viewer", "provider", "dispatcher", "patient", "sponsor"]) {
    assert.equal(isAuthorizedManager({ role, organization_id: "a" }, { organization_id: "a" }), false);
  }
  assert.equal(isAuthorizedManager({ role: "org_admin", organization_id: "a" }, { organization_id: "b" }), false);
  assert.equal(isAuthorizedManager({ role: "org_admin", organization_id: null }, { organization_id: null }), false);
  assert.equal(isAuthorizedManager({ role: "org_admin", organization_id: "a" }, { organization_id: "a" }), true);
  assert.equal(isAuthorizedManager({ role: "admin" }, { organization_id: "b" }), true);
  assert.equal(isAuthorizedManager({ role: "admin" }, null), false);
});

test("hospital path is immutable content-addressed and contains no actor uid", () => {
  const hospitalId = "A1234567-0000-0000-0000-000000000001";
  assert.equal(objectPathFor(hospitalId, "a".repeat(64), "png"),
    "hospital-media/a1234567-0000-0000-0000-000000000001/"+"a".repeat(64)+".png");
});

test("valid PNG accepted, bad MIME, oversized, malformed, SVG and excessive dimensions rejected", () => {
  assert.deepEqual(detectPhoto(png, "image/png"), {mime:"image/png",ext:"png"});
  assert.throws(() => detectPhoto(png, "image/jpeg"), /valid JPEG/);
  assert.throws(() => detectPhoto(new Uint8Array(MAX_PHOTO_BYTES + 1), "image/png"), /5 MB/);
  assert.throws(() => detectPhoto(new TextEncoder().encode("<svg/>"), "image/png"), /valid JPEG/);
  assert.throws(() => detectPhoto(png.slice(0, 24), "image/png"), /valid JPEG/);
  const excessive = Uint8Array.from(png);
  new DataView(excessive.buffer).setUint32(16, 50000);
  assert.throws(() => detectPhoto(excessive, "image/png"), /valid JPEG/);
});

test("real multipart read, including a file, and rejects dishonest oversized stream", async () => {
  const form = new FormData();
  form.set("hospital_id","a1234567-0000-0000-0000-000000000001");
  form.set("expected_image","");
  form.set("photo", new Blob([png], {type:"image/png"}), "file.png");
  const result = await readPhotoForm(new Request("https://test.invalid", {method:"POST",body:form}));
  assert.equal(result.get("expected_image"), "");
  assert.deepEqual(new Uint8Array(await result.get("photo").arrayBuffer()), png);
  await assert.rejects(readPhotoForm(new Request("https://test.invalid", {
    method:"POST", headers: {"content-type":"multipart/form-data; boundary=x"},
    body: new Uint8Array(MAX_PHOTO_BYTES + 70000),
  })), error => error.status === 413);
});

test("upload wins over an official or Google provider, gallery/logo/archived records ignored", () => {
  const rows = orderedHeroMedia([
    fixture("provider_photo","https://example.invalid/google"),
    fixture("official_website_image","https://example.invalid/official"),
    fixture("hospital_upload","https://example.invalid/deleted",{status:"archived"}),
    fixture("hospital_upload","https://example.invalid/gallery",{media_role:"gallery"}),
    fixture("hospital_upload","https://example.invalid/upload"),
  ]);
  assert.equal(rows.length,3);
  assert.equal(preferredNonProviderImage(rows,{}),"https://example.invalid/upload");
  assert.equal(preferredNonProviderImage(rows.filter(r=>r.source_type!=="hospital_upload"),{}),"https://example.invalid/official");
  assert.equal(preferredNonProviderImage(rows.filter(r=>r.source_type==="provider_photo"),{}),"");
  assert.equal(absoluteMediaUrl("https://example.invalid/functions/v1/hospital-media?hospital_id=x"),"");
});

test("legacy explicit upload preferred and metadata proxy URL not treated as static image", () => {
  const official = orderedHeroMedia([fixture("official_website_image","https://example.invalid/official")]);
  assert.equal(preferredNonProviderImage(official,{image_source:"hospital_upload",image:"https://example.invalid/legacy"}),"https://example.invalid/legacy");
  assert.equal(preferredNonProviderImage([], {image_source:"hospital_upload",image:"https://example.invalid/functions/v1/hospital-media"}),"");
});

test("review SQL is service-only, locks and archives+inserts+updates in single function; legacy protection and grants included", () => {
  const orgSql = readFileSync(new URL("../../migrations/20260219000200_org_structure.sql",import.meta.url),"utf8");
  const core = readFileSync(new URL("../../migrations/20260219010000_core_rpcs.sql",import.meta.url),"utf8");
  const sql = orgSql.slice(orgSql.indexOf('-- Local review draft: hospital-owned photo activation.')) + core.slice(core.indexOf('CREATE OR REPLACE FUNCTION public.activate_hospital_hero_upload'));
  assert.match(sql,/REVOKE INSERT, UPDATE, DELETE ON public\.hospital_media FROM PUBLIC, anon, authenticated/);
  assert.match(sql,/WHERE id = p_hospital_id FOR UPDATE/);
  assert.match(sql,/v_actor_role NOT IN \('admin', 'org_admin'\)/);
  assert.match(sql,/v_hospital\.organization_id IS DISTINCT FROM v_actor_org/);
  assert.match(sql,/FROM storage\.objects/);
  assert.match(sql,/ERRCODE = '40001'/);
  assert.ok(sql.indexOf("UPDATE public.hospital_media SET status = 'archived'") < sql.indexOf("INSERT INTO public.hospital_media"));
  assert.ok(sql.indexOf("INSERT INTO public.hospital_media") < sql.indexOf("UPDATE public.hospitals SET"));
  assert.match(sql,/REVOKE ALL ON FUNCTION public\.activate_hospital_hero_upload.+FROM PUBLIC, anon, authenticated/);
  assert.match(sql,/GRANT EXECUTE ON FUNCTION public\.activate_hospital_hero_upload.+TO service_role/);
  assert.match(sql,/CREATE TRIGGER guard_managed_hospital_hero/);
});
