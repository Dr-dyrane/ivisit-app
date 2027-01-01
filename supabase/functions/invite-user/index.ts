import { serve } from 'https://deno.land/std@0.168.0/http/server.ts'
import { createClient, type SupabaseClient, type User } from 'https://esm.sh/@supabase/supabase-js@2.91.0'

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Content-Type': 'application/json',
}

const respond = (body: Record<string, unknown>, status: number) => new Response(
  JSON.stringify(body),
  { status, headers: corsHeaders },
)

const ALLOWED_ROLES = new Set(['provider', 'viewer', 'dispatcher', 'org_admin', 'sponsor'])
const ORG_ADMIN_ROLES = new Set(['provider', 'viewer', 'dispatcher'])
const CONSOLE_INVITE_PATH = '/set-password'

const resolveConsoleInviteUrl = () => {
  const configuredUrl = String(Deno.env.get('CONSOLE_URL') || '').trim()
  if (!configuredUrl) return null

  try {
    const parsed = new URL(configuredUrl)
    const localDevelopmentHost = parsed.hostname === 'localhost' || parsed.hostname === '127.0.0.1'
    const validProtocol = parsed.protocol === 'https:' || (localDevelopmentHost && parsed.protocol === 'http:')
    const rootOnly = parsed.pathname === '/' && !parsed.search && !parsed.hash

    if (!validProtocol || !rootOnly || parsed.username || parsed.password) return null
    return `${parsed.origin}${CONSOLE_INVITE_PATH}`
  } catch {
    return null
  }
}

// A successful Auth invite is the only provenance for this in-request readback.
// Do not discover accounts by email or replay the assignment against a linked user.
const readBackAssignment = async (admin: SupabaseClient, actorClient: SupabaseClient, invite: User, actorId: string,
  email: string, organizationId: string, role: string, providerType: string | null) => {
  try {
    const targetId = invite?.id
    if (!targetId || !invite.invited_at || invite.email?.trim().toLowerCase() !== email
      || invite.user_metadata?.invited_by !== actorId || invite.user_metadata?.invitation_surface !== 'console') return false
    // Recheck current scope; no success if access was withdrawn while the request ran.
    const { data: currentActor, error: actorError } = await actorClient.from('profiles')
      .select('role, organization_id, staff_departed_at').eq('id', actorId).single()
    if (actorError || !currentActor || currentActor.staff_departed_at !== null
      || !['admin', 'org_admin'].includes(currentActor.role)
      || (currentActor.role === 'org_admin' && (currentActor.organization_id !== organizationId
        || !ORG_ADMIN_ROLES.has(role)))) return false
    const { data: org, error: orgError } = await actorClient.from('organizations')
      .select('id, is_active').eq('id', organizationId).single()
    if (orgError || org?.id !== organizationId || org.is_active !== true) return false
    const { data: authData, error: authError } = await admin.auth.admin.getUserById(targetId)
    const current = authData?.user
    if (authError || current?.id !== targetId || current.email?.trim().toLowerCase() !== email
      || current.invited_at !== invite.invited_at || current.user_metadata?.invited_by !== actorId
      || current.user_metadata?.invitation_surface !== 'console'
      || (current.banned_until && !(Date.parse(current.banned_until) <= Date.now()))) return false
    const { data: profile, error: profileError } = await admin.from('profiles')
      .select('id, role, provider_type, organization_id, onboarding_status, staff_departed_at')
      .eq('id', targetId).single()
    return !profileError && profile?.id === targetId && profile.role === role
      && profile.provider_type === (role === 'provider' ? providerType : null)
      && profile.organization_id === organizationId && profile.onboarding_status === 'complete'
      && profile.staff_departed_at === null
  } catch {
    return false
  }
}

const reviewRequired = (emailQueued: boolean | null) => respond({
  error: emailQueued === true
    ? 'Invitation queued. Check Users to verify access before sending again.'
    : 'Invitation status could not be verified. Check Users before sending again.',
  outcome: 'review_required',
  delivery: { emailQueued, roleGranted: null, organizationLinked: null },
}, emailQueued === true ? 500 : 409)

serve(async (request) => {
  if (request.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders })
  if (request.method !== 'POST') return respond({ error: 'Method not allowed.' }, 405)

  const authHeader = request.headers.get('Authorization') || ''
  if (!authHeader.startsWith('Bearer ')) return respond({ error: 'Authentication required.' }, 401)

  const supabaseUrl = Deno.env.get('SUPABASE_URL') || ''
  const serviceRoleKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') || ''
  const anonKey = Deno.env.get('SUPABASE_ANON_KEY') || ''
  // PULLBACK NOTE: Console invitation product boundary, July 2026.
  // OLD: A missing secret silently fell back to a URL that shared Auth could replace with the patient-app Site URL.
  // NEW: Fail closed unless an explicit Console origin produces the one allowed password receiver.
  const consoleInviteUrl = resolveConsoleInviteUrl()
  if (!consoleInviteUrl) {
    return respond({ error: 'Invitation delivery is not configured.' }, 503)
  }
  const admin = createClient(supabaseUrl, serviceRoleKey, {
    auth: { autoRefreshToken: false, persistSession: false },
  })

  const token = authHeader.slice('Bearer '.length)
  const { data: userData, error: userError } = await admin.auth.getUser(token)
  if (userError || !userData.user) return respond({ error: 'Authentication required.' }, 401)

  const actorClient = createClient(supabaseUrl, anonKey, {
    global: { headers: { Authorization: authHeader } },
    auth: { autoRefreshToken: false, persistSession: false },
  })

  const { data: actor, error: actorError } = await actorClient
    .from('profiles')
    .select('role, organization_id')
    .eq('id', userData.user.id)
    .single()

  if (actorError || !actor || !['admin', 'org_admin'].includes(actor.role)) {
    return respond({ error: 'Administrator access required.' }, 403)
  }

  let payload: Record<string, unknown>
  try {
    payload = await request.json()
  } catch {
    return respond({ error: 'Invalid request.' }, 400)
  }

  const email = String(payload.email || '').trim().toLowerCase()
  const role = String(payload.role || 'viewer').trim().toLowerCase()
  const providerType = String(payload.provider_type || payload.providerType || '').trim().toLowerCase() || null
  const requestedOrganizationId = String(payload.organization_id || payload.organizationId || '').trim()
  const organizationId = actor.role === 'org_admin'
    ? String(actor.organization_id || '')
    : requestedOrganizationId

  if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email) || !ALLOWED_ROLES.has(role)) {
    return respond({ error: 'Email or role is invalid.' }, 400)
  }

  if (role === 'provider' && !['hospital', 'ambulance_service', 'ambulance', 'doctor', 'driver', 'paramedic', 'pharmacy', 'clinic'].includes(providerType || '')) {
    return respond({ error: 'Choose a provider type.' }, 400)
  }

  if (!organizationId) return respond({ error: 'Organization is required.' }, 400)
  if (actor.role === 'org_admin' && (!actor.organization_id || !ORG_ADMIN_ROLES.has(role))) {
    return respond({ error: 'This role requires platform administrator approval.' }, 403)
  }

  const { data: organization, error: organizationError } = await actorClient
    .from('organizations')
    .select('id, is_active')
    .eq('id', organizationId)
    .single()

  if (organizationError || !organization?.is_active) return respond({ error: 'Organization is invalid.' }, 400)

  // Never retry the delivery operation after an ambiguous response. The returned
  // Auth identity is the only allowed target for assignment and same-request recovery.
  let invitation: { user: User }
  try {
    const { data, error: inviteError } = await admin.auth.admin.inviteUserByEmail(email, {
      redirectTo: consoleInviteUrl,
      data: {
        invited_by: userData.user.id,
        invitation_surface: 'console',
      },
    })
    if (inviteError || !data?.user?.id) return reviewRequired(null)
    invitation = { user: data.user }
  } catch {
    return reviewRequired(null)
  }

  let assignmentVerified = false
  let recovered = false
  try {
    const { data: assignment, error: profileError } = await admin.rpc('complete_console_user_invitation', {
      p_target_user_id: invitation.user.id,
      p_actor_user_id: userData.user.id,
      p_organization_id: organizationId,
      p_role: role,
      p_provider_type: providerType,
    })
    assignmentVerified = !profileError && assignment?.success === true
      && assignment.profileId === invitation.user.id && assignment.organizationId === organizationId
      && assignment.role === role && assignment.providerType === (role === 'provider' ? providerType : null)
  } catch {
    // A response failure does not establish that the transaction failed.
  }
  if (!assignmentVerified) {
    recovered = await readBackAssignment(admin, actorClient, invitation.user, userData.user.id,
      email, organizationId, role, providerType)
    if (!recovered) return reviewRequired(true)
  }

  return respond({
    success: true,
    outcome: recovered ? 'assignment_verified' : 'sent',
    delivery: {
      emailQueued: true,
      roleGranted: true,
      organizationLinked: true,
      redirectTarget: consoleInviteUrl,
    },
  }, 200)
})
