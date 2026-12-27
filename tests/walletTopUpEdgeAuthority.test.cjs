const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const ts = require('typescript');

function fixture({ authenticated = true } = {}) {
  const calls = [];
  let handler;
  const respond = (body, opts = {}) => new Response(JSON.stringify(body), {
    status: opts.status || 200,
  });
  const admin = {
    from(table) {
      calls.push(['query', table]);
      return {
        select() { return this; },
        eq(field, value) { calls.push([field, value]); return this; },
        async maybeSingle() {
          return { data: { id: 'fixture-org', stripe_account_id: 'acct_fixture',
            ivisit_fee_percentage: 2.5 }, error: null };
        },
      };
    },
  };
  const modules = {
    'https://deno.land/std@0.168.0/http/server.ts': { serve: fn => handler = fn },
    '../../_shared/http/cors.ts': { jsonResponse: respond, optionsResponse: () => respond({}) },
    '../../_shared/http/request.ts': { isOptionsRequest: req => req.method === 'OPTIONS' },
    '../../_shared/payments/customers.ts': {
      ensurePatientCustomerId: async args => {
        calls.push(['customer', args.userId]); return 'cus_fixture';
      },
    },
    '../../_shared/payments/emergencyPaymentIntent.ts': {
      paymentErrorMessage: error => error.message,
      loadEmergencyPaymentContext: async (_admin, userId, requestId) => {
        calls.push(['context', userId, requestId]);
        return { payment: { id: 'fixture-payment', organization_id: 'fixture-org' } };
      },
      getEmergencyPaymentIntent: async args => {
        calls.push(['emergency-intent', args.context.payment.organization_id,
          args.stripeAccountId, args.feePercentage]);
        return { id: 'pi_fixture', client_secret: 'secret_fixture' };
      },
    },
    '../../_shared/payments/stripe.ts': {
      createStripeClient: () => { calls.push(['stripe-client']); return {}; },
    },
    '../../_shared/supabase/auth.ts': {
      requireAuthenticatedUser: async () => {
        calls.push(['auth']);
        if (!authenticated) throw new Error('Unauthorized');
        return { user: { id: 'fixture-user', email: 'fixture@example.invalid' } };
      },
    },
    '../../_shared/supabase/clients.ts': {
      createServiceClient: () => { calls.push(['service-client']); return admin; },
    },
  };
  const { outputText } = ts.transpileModule(
    fs.readFileSync('supabase/functions/payments/create-payment-intent/index.ts', 'utf8'),
    { compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 } },
  );
  const module = { exports: {} };
  new Function('require', 'module', 'exports', outputText)(id => {
    assert.ok(id in modules, 'Unexpected import: ' + id);
    return modules[id];
  }, module, module.exports);
  return {
    calls,
    run: (body, method = 'POST') => handler(new Request('https://local.invalid', {
      method,
      ...(method === 'POST' ? { body: JSON.stringify(body) } : {}),
    })),
  };
}

test('patient top-up cannot reach service/Stripe clients or create an intent', async () => {
  const f = fixture();
  const result = await f.run({ is_top_up: true, amount: 100, currency: 'usd' });
  assert.equal(result.status, 503);
  assert.equal((await result.json()).code, 'wallet_top_up_unavailable');
  assert.deepEqual(f.calls, [['auth']]);
});

test('organization top-up cannot silently become a patient payment, even with request id', async () => {
  const f = fixture();
  const result = await f.run({ is_top_up: true, amount: 100,
    organization_id: 'fixture-org', emergency_request_id: 'fixture-emergency' });
  assert.equal(result.status, 503);
  assert.deepEqual(f.calls, [['auth']]);
});

test('authenticated canonical emergency payment keeps existing response and scoped authority', async () => {
  for (const topUpFlag of [undefined, false]) {
    const f = fixture();
    const result = await f.run({ is_top_up: topUpFlag,
      emergency_request_id: 'fixture-emergency', organization_id: 'ignored-org' });
    assert.equal(result.status, 200);
    assert.deepEqual(await result.json(), {
      clientSecret: 'secret_fixture', paymentIntentId: 'pi_fixture',
      paymentId: 'fixture-payment', customerId: 'cus_fixture',
    });
    assert.deepEqual(f.calls, [
      ['auth'], ['service-client'], ['stripe-client'],
      ['context', 'fixture-user', 'fixture-emergency'], ['query', 'organizations'],
      ['id', 'fixture-org'], ['customer', 'fixture-user'],
      ['emergency-intent', 'fixture-org', 'acct_fixture', 2.5],
    ]);
  }
});

test('unauthenticated top-up still fails auth without constructing clients', async () => {
  const f = fixture({ authenticated: false });
  const result = await f.run({ is_top_up: true, amount: 100 });
  assert.equal(result.status, 400);
  assert.deepEqual(f.calls, [['auth']]);
});

test('CORS preflight remains available without constructing clients', async () => {
  const f = fixture();
  assert.equal((await f.run(null, 'OPTIONS')).status, 200);
  assert.deepEqual(f.calls, []);
});
