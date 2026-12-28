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
const id = n => '10000000-0000-4000-8000-' + String(n).padStart(12, '0');
const [admin, dispatcher, outsider, noOrg, noProfile, org, otherOrg, hospital, alternate, ambulance, request] = Array.from({ length: 11 }, (_, i) => id(i + 1));
test('actual emergency RPCs deny absent role/scope and retain atomic offer receipts', async () => {
  const db = new PGlite();
  try {
    await db.exec(`
      CREATE SCHEMA auth;
      CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT nullif(current_setting('fixture.actor',true),'')::uuid $$;
      CREATE TABLE public.profiles(id uuid primary key, role text, organization_id uuid, full_name text, phone text);
      CREATE TABLE public.hospitals(id uuid primary key,name text,organization_id uuid);
      CREATE TABLE public.ambulances(id uuid primary key,status text,hospital_id uuid,organization_id uuid,profile_id uuid,current_call uuid,type text,vehicle_number text);
      CREATE TABLE public.emergency_requests(id uuid primary key,status text,payment_status text,hospital_id uuid,hospital_name text,dispatch_organization_id uuid,ambulance_id uuid,bed_number text,updated_at timestamptz);
      CREATE TABLE public.fixture_receipts(kind text);
      CREATE FUNCTION public.p_is_admin() RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT EXISTS (SELECT 1 FROM public.profiles WHERE id=auth.uid() AND role='admin') $$;
      CREATE FUNCTION public.canonicalize_emergency_status(text,text) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT $1 $$;
      CREATE FUNCTION public.emergency_dispatch_payment_snapshot(uuid) RETURNS jsonb LANGUAGE sql STABLE AS $$ SELECT '{"ready":true}'::jsonb $$;
      CREATE FUNCTION public.ambulance_dispatch_readiness_snapshot(uuid,uuid) RETURNS jsonb LANGUAGE sql STABLE AS $$ SELECT '{"ready":true}'::jsonb $$;
      CREATE FUNCTION public.offer_responder_assignment(uuid,uuid,uuid,text) RETURNS jsonb LANGUAGE plpgsql AS $$
      BEGIN
        INSERT INTO public.fixture_receipts VALUES ('offer');
        IF current_setting('fixture.offer',true)='unexpected' THEN RAISE EXCEPTION 'unexpected offer failure'; END IF;
        IF current_setting('fixture.offer',true)='reject' THEN RETURN '{"success":false,"error":"fixture rejection"}'::jsonb; END IF;
        RETURN '{"success":true}'::jsonb;
      END; $$;
      CREATE FUNCTION public.release_current_responder_assignment(uuid,text,text,uuid,text) RETURNS jsonb LANGUAGE plpgsql AS $$
      BEGIN INSERT INTO public.fixture_receipts VALUES ('release'); RETURN '{"success":true}'::jsonb; END; $$;
      INSERT INTO public.profiles VALUES ('${admin}','admin',null,null,null),('${dispatcher}','dispatcher','${org}',null,null),('${outsider}','dispatcher','${otherOrg}',null,null),('${noOrg}','dispatcher',null,null,null);
      INSERT INTO public.hospitals VALUES ('${hospital}','Original','${org}'),('${alternate}','Alternate','${org}');
      INSERT INTO public.ambulances VALUES ('${ambulance}','available','${hospital}','${org}',null,null,'ALS','TEST');
      INSERT INTO public.emergency_requests VALUES ('${request}','in_progress','completed','${hospital}','Original','${org}',null,'A','2026-01-01Z');
    `);
    for (const name of ['get_ambulance_dispatch_readiness', 'dispatcher_release_responder_assignment', 'console_dispatch_emergency']) await db.exec(extract(name));
    const set = (key,value) => db.query('SELECT set_config($1,$2,false)', [key,value]);
    const read = async (sql, args = []) => (await db.query(sql,args)).rows[0];
    const readiness = () => read('SELECT public.get_ambulance_dispatch_readiness($1,$2) AS result',[ambulance,request]);
    const release = () => read('SELECT public.dispatcher_release_responder_assignment($1,$2) AS result',[request,'fixture release']);
    const dispatch = () => read('SELECT public.console_dispatch_emergency($1,$2,$3,$4,$5) AS result',[request,ambulance,alternate,'Alternate','B']);
    const snapshot = () => read('SELECT * FROM public.emergency_requests WHERE id=$1',[request]);
    const receiptCount = async kind => Number((await read('SELECT count(*) AS n FROM public.fixture_receipts WHERE kind=$1',[kind])).n);
    for (const actor of [noProfile, outsider, noOrg]) {
      await set('fixture.actor',actor);
      for (const call of [readiness,release,dispatch]) await assert.rejects(call,/Unauthorized/);
    }
    for (const actor of [admin,dispatcher]) {
      await set('fixture.actor',actor);
      assert.equal((await readiness()).result.ready,true);
      assert.equal((await release()).result.success,true);
    }
    assert.equal(await receiptCount('release'),2);
    const original = await snapshot();
    await set('fixture.offer','reject');
    assert.deepEqual((await dispatch()).result,{success:false,error:'fixture rejection'});
    assert.deepEqual(await snapshot(),original);
    assert.equal(await receiptCount('offer'),0);
    await set('fixture.offer','unexpected');
    await assert.rejects(dispatch,/unexpected offer failure/);
    assert.deepEqual(await snapshot(),original);
    assert.equal(await receiptCount('offer'),0);
    await set('fixture.offer','success');
    assert.equal((await dispatch()).result.success,true);
    assert.equal((await snapshot()).hospital_id,alternate);
    assert.equal((await snapshot()).bed_number,'B');
    assert.equal(await receiptCount('offer'),1);
  } finally { await db.close(); }
});
test('all affected contracts explicitly deny missing actor role', () => {
  for (const name of ['get_ambulance_dispatch_readiness','get_eligible_ambulance_responders','staff_ambulance_responder','dispatcher_release_responder_assignment','console_create_emergency_request','console_accept_bed_emergency','console_dispatch_emergency']) {
    assert.match(extract(name),/v_actor_role IS NULL OR v_actor_role NOT IN/);
  }
});
