import { isOpenSupportTicketStatus, isResolvedSupportTicketStatus } from "../services/helpSupportService";

export const selectHelpSupportFaqs = (state) =>
  Array.isArray(state?.faqs) ? state.faqs : [];

export const selectHelpSupportTickets = (state) =>
  Array.isArray(state?.tickets) ? state.tickets : [];

export const selectOpenSupportTickets = (state) =>
  selectHelpSupportTickets(state).filter(
    (ticket) => isOpenSupportTicketStatus(ticket?.status),
  );

export const selectResolvedSupportTickets = (state) =>
  selectHelpSupportTickets(state).filter((ticket) =>
    isResolvedSupportTicketStatus(ticket?.status),
  );

export const selectLatestSupportTicket = (state) =>
  selectHelpSupportTickets(state)[0] || null;

export const selectHelpSupportReady = (state) => state?.isReady === true;
