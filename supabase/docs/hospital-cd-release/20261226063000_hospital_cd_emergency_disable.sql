-- Forward emergency disable: preserve marker, audit, evidence and safeguards; no destructive rollback.
REVOKE ALL ON FUNCTION public.approve_hospital_retirement_review(uuid,uuid,text) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.request_additional_hospital(uuid,uuid,text,text,double precision,double precision,jsonb) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.search_additional_hospital_candidates(uuid,text) FROM PUBLIC,anon,authenticated,service_role;
