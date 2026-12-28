const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");
const read = (file) => fs.readFileSync(path.join(__dirname, "..", file), "utf8").replace(/\r\n/g, "\n");
const owner = "00000000-0000-4000-8000-000000000001";
const other = "00000000-0000-4000-8000-000000000002";
const ticketId = "00000000-0000-4000-8000-000000000003";
const row = { id: ticketId, user_id: owner, subject: "Question", message: "Help", status: "open" };
const input = { userId: owner, subject: "Question", message: "Help" };

function loadService({ auth = owner, authError = null, receipt = row, insertError = null, throwOnInsert = false, list = [row], listError = null } = {}) {
  const writes = [];
  const filters = [];
  const supabase = {
    auth: { getUser: async () => ({ data: { user: auth ? { id: auth } : null }, error: authError }) },
    from(table) {
      assert.equal(table, "support_tickets");
      return {
        insert(payload) {
          writes.push(payload);
          return { select: () => ({ single: async () => {
            if (throwOnInsert) throw new Error("lost response");
            return { data: receipt, error: insertError };
          } }) };
        },
        select: () => ({
          eq: (key, value) => {
            filters.push([key, value]);
            return { order: async () => ({ data: list, error: listError }) };
          },
        }),
      };
    },
  };
  const source = read("services/helpSupportService.js").replace(/^import.*;\n/gm, "").replace(/^export default.*;\n/gm, "").replace(/\bexport const\b/g, "const");
  const exports = vm.runInNewContext(source + "\n({ helpSupportService, isConfirmedSupportTicket, normalizeSupportTicketList, normalizeSupportFaqList, isOpenSupportTicketStatus, isResolvedSupportTicketStatus })", { supabase, MOCK_FAQS: [] });
  return { ...exports, writes, filters };
}

test("only an exact server receipt can be submitted as a confirmed request", async () => {
  const { helpSupportService, writes } = loadService();
  const confirmed = await helpSupportService.createTicket(input);
  assert.equal(confirmed.id, ticketId);
  assert.equal(confirmed.userId, owner);
  assert.equal(writes.length, 1);
  assert.deepEqual(JSON.parse(JSON.stringify(writes[0])), { user_id: owner, subject: "Question", message: "Help", status: "open" });
});

for (const [name, options] of [
  ["rejected insert", { insertError: new Error("denied") }],
  ["transport failure", { throwOnInsert: true }],
  ["lost receipt", { receipt: null }],
  ["missing id", { receipt: { ...row, id: null } }],
  ["foreign receipt", { receipt: { ...row, user_id: other } }],
  ["local phantom receipt", { receipt: { ...row, id: "support_123" } }],
]) {
  test(name + " never fabricates a ticket or retries", async () => {
    const { helpSupportService, writes } = loadService(options);
    await assert.rejects(helpSupportService.createTicket(input), /Delivery not confirmed/);
    assert.equal(writes.length, 1);
  });
}

test("caller cannot request or submit under a mismatched identity", async () => {
  const { helpSupportService, writes, filters } = loadService({ auth: other });
  await assert.rejects(helpSupportService.createTicket(input), /account changed/);
  await assert.rejects(helpSupportService.listMyTickets({ userId: owner }), /account changed/);
  assert.equal(writes.length, 0);
  assert.equal(filters.length, 0);
});

test("unverified account or missing session cannot write", async () => {
  for (const options of [{ auth: null }, { authError: new Error("offline") }]) {
    const { helpSupportService, writes } = loadService(options);
    await assert.rejects(helpSupportService.createTicket(input));
    assert.equal(writes.length, 0);
  }
});

test("server history excludes foreign, unowned and phantom rows", async () => {
  const { helpSupportService, filters } = loadService({
    list: [row, { ...row, user_id: other }, { ...row, user_id: null }, { ...row, id: "support_1" }, { ...row, id: "optimistic_1" }, { ...row, id: null }],
  });
  const tickets = await helpSupportService.listMyTickets({ userId: owner });
  assert.deepEqual(Array.from(tickets, (t) => t.id), [ticketId]);
  assert.deepEqual(filters, [["user_id", owner]]);
});

test("failed history fetch is an error, not a fake successful local history", async () => {
  const { helpSupportService } = loadService({ listError: new Error("offline") });
  await assert.rejects(helpSupportService.listMyTickets({ userId: owner }), /offline/);
});

test("cached snapshots do not adopt unowned/foreign/phantom ticket rows", () => {
  const { normalizeSupportTicketList, normalizeSupportFaqList, isConfirmedSupportTicket } = loadService();
  const source = read("stores/helpSupportStore.js");
  const body = source.slice(source.indexOf("const normalizeSnapshot"), source.indexOf("let hydrationPromise"));
  const normalize = vm.runInNewContext(body + "\nnormalizeSnapshot", { normalizeSupportTicketList, normalizeSupportFaqList, isConfirmedSupportTicket });
  const mixed = [row, { ...row, user_id: other }, { ...row, user_id: null }, { ...row, id: "support_1" }];
  assert.deepEqual(Array.from(normalize({ ownerUserId: owner, tickets: mixed }).tickets, (t) => t.id), [ticketId]);
  assert.equal(normalize({ tickets: mixed }).tickets.length, 0);
  const hydrate = source.slice(source.indexOf("hydrateFromServer:"), source.indexOf("upsertTicket:"));
  assert.match(hydrate, /if \(Array\.isArray\(payload\?\.tickets\)\) \{\s*state\.ownerUserId/);
});

function composer(submitTicket, { ownerAfter = owner, confirmed = true } = {}) {
  const source = read("hooks/support/useHelpSupportScreenModel.js");
  const body = source.slice(source.indexOf("const submitComposer"), source.indexOf("const toggleFaq"));
  const state = { subject: "Question", message: "Help", visible: true, expanded: [] };
  const lock = { current: false };
  const context = {
    canSubmit: confirmed, isSubmitting: false, subject: state.subject, message: state.message, userId: owner,
    latestOwnerRef: { current: ownerAfter }, submitLockRef: lock,
    useCallback: (fn) => fn, Haptics: { impactAsync() {}, ImpactFeedbackStyle: { Medium: "medium" } },
    submitTicket, setExpandedTicketIds: (fn) => { state.expanded = fn(state.expanded); },
    setSubject: (v) => { state.subject = v; }, setMessage: (v) => { state.message = v; }, setComposeVisible: (v) => { state.visible = v; },
  };
  return { invoke: vm.runInNewContext(body + "\nsubmitComposer", context), state, lock };
}

test("composer preserves text and visibility on failed or missing receipt", async () => {
  for (const send of [async () => { throw Error("offline"); }, async () => null]) {
    const { invoke, state, lock } = composer(send);
    await invoke();
    assert.equal(state.subject, "Question");
    assert.equal(state.message, "Help");
    assert.equal(state.visible, true);
    assert.equal(lock.current, false);
  }
});

test("composer clears only on confirmed receipt for same active actor", async () => {
  const success = composer(async () => ({ id: ticketId }));
  await success.invoke();
  assert.equal(success.state.subject, "");
  assert.equal(success.state.message, "");
  assert.equal(success.state.visible, false);
  assert.deepEqual(Array.from(success.state.expanded), [ticketId]);
  const switched = composer(async () => ({ id: ticketId }), { ownerAfter: other });
  await switched.invoke();
  assert.equal(switched.state.visible, true);
  assert.equal(switched.state.subject, "Question");
});

test("rapid concurrent taps cannot initiate duplicate submissions", async () => {
  let requests = 0;
  let resolve;
  const { invoke } = composer(() => { requests++; return new Promise((r) => { resolve = r; }); });
  const first = invoke();
  await invoke();
  assert.equal(requests, 1);
  resolve({ id: ticketId });
  await first;
});

test("mutation cache uses confirmed records only; no offline pause or retry", () => {
  const source = read("hooks/support/useSupportTicketMutations.js");
  assert.match(source, /networkMode: "always"/);
  assert.match(source, /retry: false/);
  assert.doesNotMatch(source, /optimistic_|buildOptimisticTicket/);
  assert.match(source, /isConfirmedSupportTicket\(createdTicket, userId\)/);
  assert.match(read("components/helpSupport/HelpSupportComposerModal.jsx"), /accessibilityRole="alert"/);
  assert.match(read("components/helpSupport/HelpSupportScreenOrchestrator.jsx"), /submitError=\{model\.submitError\}/);
});


test("in-progress support is active, not resolved or promised a reply after closing", () => {
  const { isOpenSupportTicketStatus: active, isResolvedSupportTicketStatus: resolved } = loadService();
  assert.equal(active("open"), true);
  assert.equal(active("in_progress"), true);
  assert.equal(resolved("in_progress"), false);
  assert.equal(resolved("resolved"), true);
  assert.equal(resolved("closed"), true);
  assert.equal(active("closed"), false);
  assert.equal(resolved("unknown"), false);
  assert.match(read("hooks/support/useHelpSupportScreenModel.js"), /isResolvedSupportTicketStatus\(ticket\?\.status\)/);
  assert.match(read("components/helpSupport/HelpSupportTicketList.jsx"), /In progress/);
});
