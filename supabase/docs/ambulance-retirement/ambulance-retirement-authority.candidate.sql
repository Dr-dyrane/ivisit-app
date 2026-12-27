-- BEGIN AMBULANCE_RETIREMENT_AUTHORITY
DROP POLICY IF EXISTS "Org Admins delete idle ambulances" ON public.ambulances;
REVOKE DELETE,TRUNCATE ON public.ambulances FROM PUBLIC,anon,authenticated;
REVOKE TRUNCATE ON public.ambulances FROM service_role;
REVOKE TRUNCATE ON public.admin_audit_log FROM PUBLIC,anon,authenticated,service_role;
-- END AMBULANCE_RETIREMENT_AUTHORITY
