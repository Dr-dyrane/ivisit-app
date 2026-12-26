SELECT jsonb_build_object(
 'auth_users',(SELECT count(*) FROM auth.users WHERE id IN ('581285d0-18e3-5af5-f0af-6eff0a4bebf5'::uuid,'6d61cf7b-1f22-e2d5-57f3-e05c845c7208'::uuid,'a544421e-281b-e450-1478-a0b4ea56c43d'::uuid)),
 'profiles',(SELECT count(*) FROM public.profiles WHERE id IN ('581285d0-18e3-5af5-f0af-6eff0a4bebf5'::uuid,'6d61cf7b-1f22-e2d5-57f3-e05c845c7208'::uuid,'a544421e-281b-e450-1478-a0b4ea56c43d'::uuid)),
 'organizations',(SELECT count(*) FROM public.organizations WHERE id IN ('6f8e1d77-7daf-770b-96a6-f0e7cdea1a65'::uuid,'b9a4d2ea-8240-4675-8649-87b2d080407e'::uuid)),
 'hospitals',(SELECT count(*) FROM public.hospitals WHERE organization_id IN ('6f8e1d77-7daf-770b-96a6-f0e7cdea1a65'::uuid,'b9a4d2ea-8240-4675-8649-87b2d080407e'::uuid) OR name LIKE '%c672f325-5f88-4d84-91e6-7aedb0526ac2%'),
 'claims',(SELECT count(*) FROM public.organization_facility_claims WHERE organization_id IN ('6f8e1d77-7daf-770b-96a6-f0e7cdea1a65'::uuid,'b9a4d2ea-8240-4675-8649-87b2d080407e'::uuid)),
 'evidence',(SELECT count(*) FROM public.organization_verification_documents WHERE organization_id IN ('6f8e1d77-7daf-770b-96a6-f0e7cdea1a65'::uuid,'b9a4d2ea-8240-4675-8649-87b2d080407e'::uuid)),
 'storage_metadata',(SELECT count(*) FROM storage.objects WHERE bucket_id='documents' AND name LIKE '%c672f325-5f88-4d84-91e6-7aedb0526ac2%'),
 'audit',(SELECT count(*) FROM public.admin_audit_log WHERE admin_id IN ('581285d0-18e3-5af5-f0af-6eff0a4bebf5'::uuid,'6d61cf7b-1f22-e2d5-57f3-e05c845c7208'::uuid,'a544421e-281b-e450-1478-a0b4ea56c43d'::uuid) OR details->>'organization_id' IN ('6f8e1d77-7daf-770b-96a6-f0e7cdea1a65','b9a4d2ea-8240-4675-8649-87b2d080407e')),
 'create_receiver',to_regprocedure('public.request_additional_hospital(uuid,uuid,text,text,double precision,double precision,jsonb)') IS NOT NULL,
 'retire_receiver',to_regprocedure('public.approve_hospital_retirement_review(uuid,uuid,text)') IS NOT NULL
) AS hospital_cd_rollback_residue;
