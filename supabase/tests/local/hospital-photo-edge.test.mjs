import test, { mock } from "node:test";
import assert from "node:assert/strict";

const uuid = "a1234567-0000-0000-0000-000000000001";
const png = Uint8Array.from(Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+1mPIAAAAASUVORK5CYII=", "base64"));
let state;
let handler;
globalThis.Deno = { serve: callback => { handler = callback; } };
function reset() {
  state = {
    actor:{role:"org_admin",organization_id:"organization-a"},
    hospital:{id:uuid,organization_id:"organization-a",image:"https://hospital.invalid/original.png",image_source:"official_website_image",place_id:"test-place"},
    media:[{media_role:"hero",status:"active",is_primary:true,source_type:"official_website_image",remote_url:"https://hospital.invalid/original.png"}],
    objects:new Map(),uploads:0,activations:0,providerCalls:0,uploadFails:false,activationFails:false,
  };
}
reset();

const supabase = {
  auth:{getUser:async token=>token==="valid-user" ? {data:{user:{id:"actor-id"}}}:{data:{user:null},error:{message:"bad auth"}}},
  from(table) {
    let filters={};
    return {
      select(){return this;},eq(key,val){filters[key]=val;return this;},order(){return this;},
      async maybeSingle() {
        if (table==="profiles") return {data:state.actor};
        if (table==="hospitals") return {data:state.hospital?.id===filters.id ? state.hospital:null};
        if (table==="hospital_media") return {data:state.media.find(x=>x.status==="active"&&x.is_primary) || null};
        throw Error("unexpected table "+table);
      },
      then(resolve,reject) {
        return Promise.resolve({data:state.media.filter(x=>Object.entries(filters).every(([k,v])=>k==="hospital_id"||x[k]===v))}).then(resolve,reject);
      }
    };
  },
  storage:{from(bucket) {
    assert.equal(bucket,"images");
    return {
      async upload(path,bytes,opts) {
        state.uploads++;
        assert.equal(opts.upsert,false);
        if(state.uploadFails||state.objects.has(path)) return {error:{message:"mock upload failed"}};
        state.objects.set(path,{size:bytes.length,mimetype:opts.contentType}); return {};
      },
      async list(folder,{search}) {
        const data=[...state.objects].filter(([key])=>key===folder+"/"+search)
          .map(([key,metadata])=>({name:key.slice(folder.length+1),metadata}));return {data};
      },
    };
  }},
  async rpc(name,args) {
    assert.equal(name,"activate_hospital_hero_upload");
    state.activations++;
    assert.equal(args.p_actor_id,"actor-id");
    assert.equal(args.p_hospital_id,uuid);
    assert.ok(state.objects.has(args.p_object_path));
    if(state.activationFails) return {error:{code:"XX000"}};
    if(state.hospital.image_source==="hospital_upload"&&state.media.some(m=>m.status==="active"&&m.remote_url===args.p_remote_url)){
      return {data:{success:true,id:uuid,image:state.hospital.image,image_source:"hospital_upload"}};
    }
    if(state.hospital.image!==args.p_expected_image)return {error:{code:"40001"}};
    state.media.forEach(m=>{m.status="archived";m.is_primary=false;});
    state.media.push({media_role:"hero",status:"active",is_primary:true,source_type:"hospital_upload",remote_url:args.p_remote_url});
    state.hospital.image=args.p_canonical_image;
    state.hospital.image_source="hospital_upload";
    return {data:{success:true,id:uuid,image:args.p_canonical_image,image_source:"hospital_upload",image_confidence:1,image_synced_at:"2026-12-24T00:00:00Z"}};
  }
};
mock.module(new URL("../../functions/_shared/supabase/clients.ts",import.meta.url).href,{
  namedExports:{createServiceClient:()=>supabase}
});
mock.module(new URL("../../functions/_shared/env/env.ts",import.meta.url).href,{
  namedExports:{getEnv:(...names)=>names.includes("SUPABASE_URL")?"https://project.invalid":"test-key",getBooleanEnv:()=>true}
});
mock.module(new URL("../../functions/_shared/domain/providers/googlePlaces.ts",import.meta.url).href,{
  namedExports:{fetchGoogleProviderPhotoByNameUrl:async()=>{state.providerCalls++;return "https://google.invalid/provider";},fetchGoogleProviderPhotoUrl:async()=>{state.providerCalls++;return "https://google.invalid/provider";}}
});
await import("../../functions/hospital-media-upload/index.ts");
const upload=handler;
await import("../../functions/hospital-media/index.ts");
const resolve=handler;

function request({expected=state.hospital.image,token="valid-user",photo=png,type="image/png",hospital=uuid}={}) {
  const form=new FormData();
  form.set("hospital_id",hospital);
  form.set("expected_image",expected||"");
  form.set("photo",new Blob([photo],{type}),"image.png");
  return new Request("https://project.invalid/functions/v1/hospital-media-upload",{
    method:"POST",body:form,headers: token ? {authorization:"Bearer "+token}:{}
  });
}
test("POST authorizes real request, activates canonical version, resolver returns new object without Google",async()=>{
  reset();
  const previous=state.hospital.image;
  const res=await upload(request());
  assert.equal(res.status,200);
  const body=await res.json();
  assert.ok(body.success);
  assert.match(body.image,/hospital-media\?hospital_id=.*&v=/);
  assert.notEqual(body.image,previous);
  assert.equal(state.activations,1);
  assert.equal(state.media.filter(m=>m.status==="active"&&m.is_primary).length,1);
  const redirect=await resolve(new Request(body.image));
  assert.equal(redirect.status,302);
  assert.match(redirect.headers.get("Location"), /storage\/v1\/object\/public\/images\/hospital-media\//);
  assert.equal(redirect.headers.get("Cache-Control"),"no-store");
  assert.equal(state.providerCalls,0);
  const first=body.image;
  const retry=await upload(request({expected:previous}));
  assert.equal(retry.status,200);
  assert.equal((await retry.json()).image,first);
});
test("unauthenticated, viewer, cross-org and wrong hospital denied before any storage write",async()=>{
  reset();
  assert.equal((await upload(request({token:null}))).status,401);
  state.actor.role="provider";
  assert.equal((await upload(request())).status,403);
  state.actor.role="org_admin";state.actor.organization_id="organization-b";
  assert.equal((await upload(request())).status,403);
  state.actor.organization_id="organization-a";
  assert.equal((await upload(request({hospital:"b1234567-0000-0000-0000-000000000001"}))).status,403);
  assert.equal(state.uploads,0);
  assert.equal(state.activations,0);
});
test("stale different photo rejected, invalid MIME rejected, storage failure never activates",async()=>{
  reset();
  assert.equal((await upload(request({expected:"https://wrong.invalid"}))).status,409);
  assert.equal((await upload(request({type:"image/jpeg"}))).status,400);
  assert.equal(state.uploads,0);
  state.uploadFails=true;
  assert.equal((await upload(request())).status,503);
  assert.equal(state.activations,0);
  assert.equal(state.hospital.image,"https://hospital.invalid/original.png");
});
test("activation failure retains prior image and leaves immutable orphan for later cleanup",async()=>{
  reset();
  state.activationFails=true;
  assert.equal((await upload(request())).status,503);
  assert.equal(state.hospital.image,"https://hospital.invalid/original.png");
  assert.equal(state.objects.size,1);
  state.activationFails=false;
  assert.equal((await upload(request())).status,200);
  assert.equal(state.objects.size,1);
});
test("official hero redirects directly, provider-only hero still resolves Google",async()=>{
  reset();
  const url="https://project.invalid/functions/v1/hospital-media?hospital_id="+uuid;
  let res=await resolve(new Request(url));
  assert.equal(res.headers.get("Location"),"https://hospital.invalid/original.png");
  assert.equal(state.providerCalls,0);
  state.hospital.image_source="provider_photo";
  state.media=[{media_role:"hero",status:"active",is_primary:true,source_type:"provider_photo",provider_photo_ref:"test-ref"}];
  res=await resolve(new Request(url));
  assert.equal(res.headers.get("Location"),"https://google.invalid/provider");
  assert.equal(state.providerCalls,1);
});
