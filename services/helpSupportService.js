import { supabase } from "./supabase";
import { MOCK_FAQS } from "../constants/faqs";

const FAQ_TABLE = "support_faqs";
const TICKET_TABLE = "support_tickets";

const buildFallbackFaqId = (faq, index) =>
  faq?.id != null && faq.id !== "" ? String(faq.id) : `faq_${index + 1}`;

// The canonical support_tickets primary key is a server-generated UUID.
const TICKET_UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export const isConfirmedSupportTicket = (ticket, userId) =>
  Boolean(
    userId &&
      TICKET_UUID.test(String(ticket?.id || "")) &&
      String(ticket?.userId ?? ticket?.user_id ?? "") === String(userId),
  );

export const isOpenSupportTicketStatus = (status) =>
  ["open", "pending", "in_progress"].includes(String(status || "").toLowerCase());

export const isResolvedSupportTicketStatus = (status) =>
  ["resolved", "closed"].includes(String(status || "").toLowerCase());

export const SUPPORT_DELIVERY_UNCONFIRMED =
  "Delivery not confirmed. Check your requests before trying again.";

// PULLBACK NOTE: Help Support Layer 1 service.
// Owns: canonical server normalization, confirmed receipts, and realtime wiring.
// Does NOT own: query cache, persisted cross-surface runtime state, or UI lifecycle.

export const normalizeSupportFaq = (faq = {}, index = 0) => ({
  ...faq,
  id:
    faq?.id != null && faq.id !== ""
      ? String(faq.id)
      : buildFallbackFaqId(faq, index),
  question: typeof faq?.question === "string" ? faq.question.trim() : "",
  answer: typeof faq?.answer === "string" ? faq.answer.trim() : "",
  category: typeof faq?.category === "string" ? faq.category.trim() : null,
  rank: Number.isFinite(Number(faq?.rank)) ? Number(faq.rank) : index,
});

export const normalizeSupportFaqList = (faqs) =>
  (Array.isArray(faqs) ? faqs : [])
    .map((faq, index) => normalizeSupportFaq(faq, index))
    .sort((left, right) => left.rank - right.rank);

export const normalizeSupportTicket = (ticket = {}) => ({
  ...ticket,
  id:
    ticket?.id != null && ticket.id !== ""
      ? String(ticket.id)
      : null,
  userId:
    ticket?.userId != null && ticket.userId !== ""
      ? String(ticket.userId)
      : ticket?.user_id != null && ticket.user_id !== ""
        ? String(ticket.user_id)
        : null,
  subject: typeof ticket?.subject === "string" ? ticket.subject.trim() : "",
  message: typeof ticket?.message === "string" ? ticket.message.trim() : "",
  status:
    typeof ticket?.status === "string"
      ? ticket.status.trim().toLowerCase()
      : "open",
  adminResponse:
    typeof ticket?.adminResponse === "string"
      ? ticket.adminResponse.trim()
      : typeof ticket?.admin_response === "string"
        ? ticket.admin_response.trim()
        : null,
  createdAt:
    ticket?.createdAt || ticket?.created_at || new Date().toISOString(),
  updatedAt:
    ticket?.updatedAt ||
    ticket?.updated_at ||
    ticket?.createdAt ||
    ticket?.created_at ||
    new Date().toISOString(),
});

export const normalizeSupportTicketList = (tickets) =>
  (Array.isArray(tickets) ? tickets : [])
    .map((ticket) => normalizeSupportTicket(ticket))
    .sort((left, right) => {
      const rightTime = new Date(
        right?.updatedAt || right?.createdAt || 0,
      ).getTime();
      const leftTime = new Date(
        left?.updatedAt || left?.createdAt || 0,
      ).getTime();
      return rightTime - leftTime;
    });

const mapTicketFromDb = (row = {}) =>
  normalizeSupportTicket({
    ...row,
    userId: row.user_id,
    adminResponse: row.admin_response,
    createdAt: row.created_at,
    updatedAt: row.updated_at,
  });

const mapTicketToDb = (ticket = {}) => ({
  user_id: ticket.userId,
  subject: ticket.subject,
  message: ticket.message,
  status: ticket.status,
});

const requireUserId = async (options = {}) => {
  const { data, error } = await supabase.auth.getUser();
  const userId = data?.user?.id ? String(data.user.id) : null;
  if (error) {
    throw new Error("Could not verify your account. Check your connection and try again.");
  }
  if (!userId) {
    throw new Error("Sign in again to access your support requests.");
  }
  if (options?.userId && String(options.userId) !== userId) {
    throw new Error("Your account changed. Reopen Support to continue.");
  }
  return userId;
};

export const helpSupportService = {
  async listFAQs() {
    try {
      const { data, error } = await supabase
        .from(FAQ_TABLE)
        .select("*")
        .order("rank", { ascending: true });

      if (error) throw error;
      if (!Array.isArray(data) || data.length === 0) {
        return normalizeSupportFaqList(MOCK_FAQS);
      }

      return normalizeSupportFaqList(data);
    } catch (_error) {
      return normalizeSupportFaqList(MOCK_FAQS);
    }
  },

  async listMyTickets(options = {}) {
    const userId = await requireUserId(options);
    const { data, error } = await supabase
      .from(TICKET_TABLE)
      .select("*")
      .eq("user_id", userId)
      .order("updated_at", { ascending: false });
    if (error) throw error;
    if (!Array.isArray(data)) throw new Error("Could not confirm your support requests.");
    return normalizeSupportTicketList(
      data.filter((row) => isConfirmedSupportTicket(row, userId)).map(mapTicketFromDb),
    );
  },

  async createTicket({ subject, message, userId }) {
    if (!userId) throw new Error("Sign in to send a support request.");
    const resolvedUserId = await requireUserId({ userId });
    const payload = normalizeSupportTicket({
      userId: resolvedUserId,
      subject: subject || "Support request",
      message: message || "",
      status: "open",
      adminResponse: null,
      createdAt: new Date().toISOString(),
      updatedAt: new Date().toISOString(),
    });

    try {
      const { data, error } = await supabase
        .from(TICKET_TABLE)
        .insert(mapTicketToDb(payload))
        .select("*")
        .single();

      if (error || !isConfirmedSupportTicket(data, resolvedUserId)) {
        throw new Error(SUPPORT_DELIVERY_UNCONFIRMED);
      }
      return mapTicketFromDb(data);
    } catch (_error) {
      // A response can be lost after commit: never fabricate a receipt or retry automatically.
      throw new Error(SUPPORT_DELIVERY_UNCONFIRMED);
    }
  },

  subscribe(userId, onEvent) {
    if (!userId || typeof onEvent !== "function") {
      return { unsubscribe: () => {} };
    }

    try {
      const channel = supabase
        .channel(`support_tickets_${userId}_${Date.now()}`)
        .on(
          "postgres_changes",
          {
            event: "*",
            schema: "public",
            table: TICKET_TABLE,
            filter: `user_id=eq.${userId}`,
          },
          onEvent,
        )
        .subscribe();

      return {
        unsubscribe: () => {
          supabase.removeChannel(channel);
        },
      };
    } catch (_error) {
      return { unsubscribe: () => {} };
    }
  },
};

export default helpSupportService;
