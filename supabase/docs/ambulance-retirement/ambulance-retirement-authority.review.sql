-- BEGIN AMBULANCE_RETIREMENT_AUTHORITY
DROP POLICY IF EXISTS "Org Admins delete idle ambulances" ON public.ambulances;
REVOKE DELETE ON public.ambulances FROM PUBLIC,anon,authenticated;
-- END AMBULANCE_RETIREMENT_AUTHORITY
