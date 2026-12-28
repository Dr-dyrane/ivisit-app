import fs from 'node:fs';
import assert from 'node:assert/strict';
import { test } from 'node:test';
const { PGlite } = await import(process.env.IVISIT_PGLITE_MODULE || '@electric-sql/pglite');
const pillar = fs.readFileSync(new URL('../../migrations/20260219010000_core_rpcs.sql', import.meta.url), 'utf8');
function extract(name) {
  const start = pillar.indexOf('CREATE OR REPLACE FUNCTION public.' + name + '(');
  const end = pillar.indexOf('\n$$ LANGUAGE', start);
  assert.ok(start >= 0 && end >= start, name);
  return pillar.slice(start, pillar.indexOf(';', end) + 1);
}
const id = n => '20000000-0000-4000-8000-' + String(n).padStart(12, '0');
const [admin, operator, outside, missingProfile, nullRole, patient, org, otherOrg, facility, discharge, cancellation, ambulance, terminal,noOrg,orgAdmin,foreignAdmin] = Array.from({length:16},(_,i)=>id(i+1));
test('bed service termination scope precedes idempotent return and denies missing profile', async () => {
  const db = new PGlite();
  try {
    await db.exec(`
      CREATE SCHEMA auth;
      CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT nullif(current_setting('fixture.actor',true),'')::uuid $$;
      CREATE TABLE public.profiles(id uuid primary key, role text, organization_id uuid);
      CREATE TABLE public.hospitals(id uuid primary key, organization_id uuid);
      CREATE TABLE public.emergency_requests(id uuid primary key, hospital_id uuid, service_type text, status text, updated_at timestamptz);
      CREATE TABLE public.fixture_receipts(source text);
      CREATE FUNCTION public.get_entity_id(text) RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT null::uuid $$;
      CREATE FUNCTION public.canonicalize_emergency_status(text,text) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT $1 $$;
      CREATE FUNCTION public.is_valid_emergency_status_transition(text,text) RETURNS boolean LANGUAGE sql IMMUTABLE AS $$ SELECT ($1,$2) IN (('arrived','completed'),('accepted','cancelled')) $$;
      CREATE FUNCTION public.set_emergency_transition_context(p_source text,p_reason text,p_actor_id uuid,p_actor_role text,p_metadata jsonb,p_allow_status_write boolean) RETURNS void LANGUAGE plpgsql AS $$ BEGIN INSERT INTO public.fixture_receipts VALUES (p_source); END; $$;
      INSERT INTO public.profiles VALUES ('${admin}','admin',NULL),('${operator}','dispatcher','${org}'),('${outside}','dispatcher','${otherOrg}'),('${nullRole}',NULL,'${org}'),('${patient}','patient','${org}'),('${noOrg}','dispatcher',NULL),('${orgAdmin}','org_admin','${org}'),('${foreignAdmin}','org_admin','${otherOrg}');
      INSERT INTO public.hospitals VALUES ('${facility}','${org}');
      INSERT INTO public.emergency_requests VALUES
        ('${discharge}','${facility}','bed','arrived','2026-01-01Z'),
        ('${cancellation}','${facility}','bed','accepted','2026-01-01Z'),
        ('${ambulance}','${facility}','ambulance','arrived','2026-01-01Z'),
        ('${terminal}','${facility}','bed','completed','2026-01-01Z');
    `);
    for(const name of ['discharge_patient','cancel_bed_reservation']) await db.exec(extract(name));
    const actor = a => db.query('SELECT set_config($1,$2,false)',['fixture.actor',a]);
    const call = async (name,request) => (await db.query(`SELECT public.${name}($1) AS result`,[request])).rows[0].result;
    const state = async request => (await db.query('SELECT status FROM public.emergency_requests WHERE id=$1',[request])).rows[0].status;
    const receipts = async () => Number((await db.query('SELECT count(*) AS n FROM public.fixture_receipts')).rows[0].n);
    for(const a of [missingProfile,nullRole,patient,outside,noOrg,foreignAdmin,'']) {
      await actor(a);
      await assert.rejects(()=>call('discharge_patient',discharge),/Unauthorized/);
      await assert.rejects(()=>call('discharge_patient',terminal),/Unauthorized/);
      await assert.rejects(()=>call('cancel_bed_reservation',cancellation),/Unauthorized/);
      await assert.rejects(()=>call('cancel_bed_reservation',terminal),/Unauthorized/);
    }
    assert.equal(await state(discharge),'arrived'); assert.equal(await state(cancellation),'accepted'); assert.equal(await receipts(),0);
    await actor(operator);
    assert.equal(await call('discharge_patient',ambulance),false);
    assert.equal(await call('discharge_patient',discharge),true); assert.equal(await call('discharge_patient',discharge),true);
    assert.equal(await call('cancel_bed_reservation',cancellation),true); assert.equal(await call('cancel_bed_reservation',cancellation),true);
    assert.equal(await state(discharge),'completed'); assert.equal(await state(cancellation),'cancelled'); assert.equal(await receipts(),2);
    for(const a of [missingProfile,nullRole,patient,outside,noOrg,foreignAdmin,'']) {
      await actor(a);
      await assert.rejects(()=>call('discharge_patient',discharge),/Unauthorized/);
      await assert.rejects(()=>call('cancel_bed_reservation',cancellation),/Unauthorized/);
    }
    await actor(orgAdmin);
    assert.equal(await call('discharge_patient',discharge),true);
    assert.equal(await call('cancel_bed_reservation',cancellation),true);
    await actor(admin);
    assert.equal(await call('discharge_patient',discharge),true);
    assert.equal(await call('cancel_bed_reservation',cancellation),true);
    assert.equal(await receipts(),2);
    await actor('');
    await db.query('SELECT set_config($1,$2,false)',['request.jwt.claims','{"role":"service_role"}']);
    assert.equal(await call('discharge_patient',discharge),true);
    assert.equal(await call('cancel_bed_reservation',cancellation),true);
    assert.equal(await receipts(),2);
  } finally { await db.close(); }
});
