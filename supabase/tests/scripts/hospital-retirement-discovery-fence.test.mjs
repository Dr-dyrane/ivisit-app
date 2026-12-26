import test from 'node:test';
import assert from 'node:assert/strict';
import { withoutRetiredProviderRows } from '../../functions/_shared/domain/providers/retirementDiscovery.ts';
import { readFileSync } from 'node:fs';
test('exact ordinals suppress retired canonical and normalized raw identities without changing remaining rows',async()=>{
 const rows=[{id:'retired-id',name:'Retired'},{place_id:'retired-google',name:'Retired Google'},{place_id:'open-google',name:'Open'}];
 const actual=await withoutRetiredProviderRows({rpc:async(name,{candidates})=>{
  assert.equal(name,'retired_provider_discovery_ordinals'); assert.equal(candidates[1].place_id,'retired-google');return {data:[1,2]};
 }},rows);
 assert.deepEqual(actual,[rows[2]]);
});
test('failure or malformed ordinal fails closed, even after a successful prior batch',async()=>{
 const rows=Array.from({length:251},(_,i)=>({name:String(i)}));
 let calls=0;
 assert.deepEqual(await withoutRetiredProviderRows({rpc:async()=>++calls===1?{data:[]}:{error:'timeout',data:null}},rows),[]);
 assert.equal(calls,2);
 for(const data of [null,[0],[252],['1']]) assert.deepEqual(await withoutRetiredProviderRows({rpc:async()=>({data})},rows.slice(0,2)),[]);
});
test('every actual Edge return path invokes the same helper including nonpersisted exploration and directory capture',()=>{
 const handler=readFileSync(new URL('../../functions/discovery/discover-hospitals/handler.ts',import.meta.url),'utf8');
 for(const pattern of ['withoutRetiredProviderRows(directoryClient, normalizeGoogleDirectoryRows','data: await withoutRetiredProviderRows(directoryClient, normalizedRows)','withoutRetiredProviderRows(enrichmentClient, [{ place_id: placeId }])','withoutRetiredProviderRows(enrichmentClient, [enrichedRow])','withoutRetiredProviderRows(supabaseClient, normalizeExternalProviderRows','data: await withoutRetiredProviderRows(supabaseClient, limitedResults)']) assert(handler.includes(pattern),pattern);
});
