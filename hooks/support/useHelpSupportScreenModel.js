import { useAtom, useAtomValue } from "jotai";
import { useLocalSearchParams } from "expo-router";
import * as Haptics from "expo-haptics";
import { useCallback, useEffect, useMemo, useRef } from "react";
import { useHelpSupport } from "../../contexts/HelpSupportContext";
import {
  helpSupportCanSubmitAtom,
  helpSupportAskFeedbackByProposalAtom,
  helpSupportAskQueryAtom,
  helpSupportAskSubmittedQueryAtom,
  helpSupportComposeVisibleAtom,
  helpSupportDraftOwnerAtom,
  helpSupportExpandedFaqIdsAtom,
  helpSupportExpandedTicketIdsAtom,
  helpSupportMessageAtom,
  helpSupportSubjectAtom,
} from "../../atoms/helpSupportAtoms";
import { HELP_SUPPORT_SCREEN_COPY } from "../../components/helpSupport/helpSupport.content";
import { createHelpSupportAnswerProposal } from "../../services/helpSupportAnswerProposalService";

import { isOpenSupportTicketStatus, isResolvedSupportTicketStatus } from "../../services/helpSupportService";

function normalizeRouteTicketId(value) {
  if (typeof value === "string" && value.length > 0) return value;
  if (Array.isArray(value) && typeof value[0] === "string") return value[0];
  return null;
}

function toggleId(list, targetId) {
  const next = Array.isArray(list) ? list : [];
  if (next.includes(targetId)) {
    return next.filter((id) => id !== targetId);
  }
  return [...next, targetId];
}

function formatTicketDate(value) {
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) {
    return HELP_SUPPORT_SCREEN_COPY.rows.ticketDateFallback;
  }

  return date.toLocaleDateString(undefined, {
    month: "short",
    day: "numeric",
  });
}

function toTicketSection(label, items) {
  return {
    key: label.toLowerCase().replace(/\s+/g, "-"),
    label,
    items,
  };
}

export function useHelpSupportScreenModel() {
  const { ticketId } = useLocalSearchParams();
  const {
    faqs,
    tickets,
    loading,
    isRefreshing,
    error,
    submitTicket,
    refresh,
    retry,
    isSubmitting,
    submitError,
    userId,
    authLoading,
  } = useHelpSupport();

  const [composeVisible, setComposeVisible] = useAtom(
    helpSupportComposeVisibleAtom,
  );
  const [subject, setSubject] = useAtom(helpSupportSubjectAtom);
  const [message, setMessage] = useAtom(helpSupportMessageAtom);
  const [expandedFaqIds, setExpandedFaqIds] = useAtom(
    helpSupportExpandedFaqIdsAtom,
  );
  const [expandedTicketIds, setExpandedTicketIds] = useAtom(
    helpSupportExpandedTicketIdsAtom,
  );
  const [askQuery, setAskQuery] = useAtom(helpSupportAskQueryAtom);
  const [askSubmittedQuery, setAskSubmittedQuery] = useAtom(
    helpSupportAskSubmittedQueryAtom,
  );
  const [askFeedbackByProposal, setAskFeedbackByProposal] = useAtom(
    helpSupportAskFeedbackByProposalAtom,
  );
  const hasContent = useAtomValue(helpSupportCanSubmitAtom);
  const [draftOwnerId, setDraftOwnerId] = useAtom(helpSupportDraftOwnerAtom);
  const canSubmit = Boolean(userId && draftOwnerId === userId && hasContent);
  const latestOwnerRef = useRef(userId);
  latestOwnerRef.current = userId;
  const submitLockRef = useRef(false);
  useEffect(() => {
    if (authLoading || draftOwnerId === userId) return;
    setSubject("");
    setMessage("");
    setComposeVisible(false);
    setDraftOwnerId(userId);
  }, [authLoading, draftOwnerId, setComposeVisible, setDraftOwnerId, setMessage, setSubject, userId]);

  const askProposal = useMemo(
    () =>
      createHelpSupportAnswerProposal({ question: askSubmittedQuery, faqs }),
    [askSubmittedQuery, faqs],
  );
  const askProposalKey = useMemo(
    () =>
      askProposal.kind === "idle"
        ? null
        : `${askProposal.kind}:${askProposal.source?.id || "none"}:${askProposal.question}`,
    [askProposal],
  );
  const askFeedback = askProposalKey
    ? askFeedbackByProposal[askProposalKey] || null
    : null;

  const highlightedTicketId = normalizeRouteTicketId(ticketId);
  const expandedTicketIdSet = useMemo(() => {
    const routeManagedIds = highlightedTicketId ? [highlightedTicketId] : [];
    return new Set([...routeManagedIds, ...expandedTicketIds]);
  }, [expandedTicketIds, highlightedTicketId]);

  const openTickets = useMemo(
    () =>
      (Array.isArray(tickets) ? tickets : []).filter((ticket) =>
        isOpenSupportTicketStatus(ticket?.status),
      ),
    [tickets],
  );
  const resolvedTickets = useMemo(
    () =>
      (Array.isArray(tickets) ? tickets : []).filter(
        (ticket) =>
          isResolvedSupportTicketStatus(ticket?.status),
      ),
    [tickets],
  );
  const ticketSections = useMemo(() => {
    const sections = [];
    if (openTickets.length > 0) {
      sections.push(
        toTicketSection(HELP_SUPPORT_SCREEN_COPY.rows.openGroup, openTickets),
      );
    }
    if (resolvedTickets.length > 0) {
      sections.push(
        toTicketSection(
          HELP_SUPPORT_SCREEN_COPY.rows.resolvedGroup,
          resolvedTickets,
        ),
      );
    }
    return sections;
  }, [openTickets, resolvedTickets]);
  const latestTicket = tickets[0] || null;

  const headerSubtitle =
    openTickets.length > 0
      ? `${openTickets.length} open`
      : tickets.length > 0
        ? "Support history"
        : HELP_SUPPORT_SCREEN_COPY.messages.faqReady;

  const openCountLabel =
    openTickets.length === 1
      ? "1 open request"
      : `${openTickets.length} open requests`;
  const answeredCountLabel =
    resolvedTickets.length === 1
      ? "1 resolved request"
      : `${resolvedTickets.length} resolved requests`;
  const faqCountLabel =
    faqs.length === 1 ? "1 quick answer" : `${faqs.length} quick answers`;

  const latestTicketLabel = latestTicket?.subject
    ? latestTicket.subject
    : HELP_SUPPORT_SCREEN_COPY.island.latestFallback;
  const latestStatusLabel = latestTicket?.adminResponse
    ? HELP_SUPPORT_SCREEN_COPY.rows.response
    : isResolvedSupportTicketStatus(latestTicket?.status)
      ? (latestTicket.status === "closed" ? "Closed" : "Resolved")
      : HELP_SUPPORT_SCREEN_COPY.rows.awaitingReply;

  const openComposer = useCallback(() => {
    Haptics.impactAsync(Haptics.ImpactFeedbackStyle.Light);
    setComposeVisible(true);
  }, [setComposeVisible]);

  const submitAsk = useCallback(() => {
    if (!askQuery.trim()) return;
    Haptics.impactAsync(Haptics.ImpactFeedbackStyle.Light);
    setAskSubmittedQuery(askQuery);
  }, [askQuery, setAskSubmittedQuery]);

  const changeAskQuery = useCallback(
    (nextValue) => {
      setAskQuery(nextValue);
      if (askSubmittedQuery) setAskSubmittedQuery("");
    },
    [askSubmittedQuery, setAskQuery, setAskSubmittedQuery],
  );

  const setAskFeedback = useCallback(
    (value) => {
      if (!askProposalKey || (value !== "useful" && value !== "not_useful")) {
        return;
      }
      Haptics.impactAsync(Haptics.ImpactFeedbackStyle.Light);
      setAskFeedbackByProposal((current) => ({
        ...(current || {}),
        [askProposalKey]: value,
      }));
    },
    [askProposalKey, setAskFeedbackByProposal],
  );

  const escalateAsk = useCallback(() => {
    const draft = askProposal.escalationDraft;
    if (!draft) return;
    Haptics.impactAsync(Haptics.ImpactFeedbackStyle.Light);
    setSubject(draft.subject);
    setMessage(draft.message);
    setComposeVisible(true);
  }, [askProposal.escalationDraft, setComposeVisible, setMessage, setSubject]);

  const hideComposer = useCallback(() => {
    setComposeVisible(false);
  }, [setComposeVisible]);

  const discardComposer = useCallback(() => {
    setSubject("");
    setMessage("");
    setComposeVisible(false);
  }, [setComposeVisible, setMessage, setSubject]);

  const submitComposer = useCallback(async () => {
    if (!canSubmit || isSubmitting || submitLockRef.current) return;

    Haptics.impactAsync(Haptics.ImpactFeedbackStyle.Medium);
    submitLockRef.current = true;
    try {
      const createdTicket = await submitTicket({
        subject: subject.trim(),
        message: message.trim(),
      });
      if (!createdTicket?.id || latestOwnerRef.current !== userId) return;
      setExpandedTicketIds((current) =>
        current.includes(createdTicket.id)
          ? current
          : [createdTicket.id, ...current],
      );
      setSubject("");
      setMessage("");
      setComposeVisible(false);
    } catch (_error) {
      // The mutation surfaces the error. Keep the user's input and never auto-resend.
    } finally {
      submitLockRef.current = false;
    }
  }, [
    canSubmit,
    isSubmitting,
    message,
    setComposeVisible,
    setExpandedTicketIds,
    setMessage,
    setSubject,
    subject,
    submitTicket,
    userId,
  ]);

  const toggleFaq = useCallback(
    (faqId) => {
      if (!faqId) return;
      Haptics.impactAsync(Haptics.ImpactFeedbackStyle.Light);
      setExpandedFaqIds((current) => toggleId(current, faqId));
    },
    [setExpandedFaqIds],
  );

  const toggleTicket = useCallback(
    (ticketEntryId) => {
      if (!ticketEntryId) return;
      Haptics.impactAsync(Haptics.ImpactFeedbackStyle.Light);
      setExpandedTicketIds((current) => toggleId(current, ticketEntryId));
    },
    [setExpandedTicketIds],
  );

  const retrySync = useCallback(async () => {
    retry();
    await refresh();
  }, [refresh, retry]);

  return {
    faqs,
    tickets,
    ticketSections,
    latestTicket,
    loading,
    isRefreshing,
    error,
    composeVisible: Boolean(userId && draftOwnerId === userId && composeVisible),
    subject: draftOwnerId === userId ? subject : "",
    message: draftOwnerId === userId ? message : "",
    submitError: draftOwnerId === userId ? submitError : null,
    canSubmit,
    isSubmitting,
    askQuery,
    askProposal,
    askFeedback,
    expandedFaqIds: new Set(expandedFaqIds),
    expandedTicketIds: expandedTicketIdSet,
    highlightedTicketId,
    headerSubtitle,
    centerTitle: HELP_SUPPORT_SCREEN_COPY.center.title,
    openCountLabel,
    answeredCountLabel,
    faqCountLabel,
    latestTicketLabel,
    latestStatusLabel,
    hasTickets: tickets.length > 0,
    hasFaqs: faqs.length > 0,
    formatTicketDate,
    onRefresh: refresh,
    onRetry: retrySync,
    onOpenComposer: openComposer,
    onHideComposer: hideComposer,
    onDiscardComposer: discardComposer,
    onSubmitComposer: submitComposer,
    onSubjectChange: setSubject,
    onMessageChange: setMessage,
    onAskQueryChange: changeAskQuery,
    onAskSubmit: submitAsk,
    onAskFeedback: setAskFeedback,
    onEscalateAsk: escalateAsk,
    onToggleFaq: toggleFaq,
    onToggleTicket: toggleTicket,
  };
}

export default useHelpSupportScreenModel;
