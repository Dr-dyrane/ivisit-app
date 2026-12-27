import { useCallback, useMemo } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import {
  helpSupportService,
  isConfirmedSupportTicket,
} from "../../services/helpSupportService";
import { useHelpSupportStore } from "../../stores/helpSupportStore";
import { helpSupportQueryKeys } from "./helpSupport.queryKeys";

export function useSupportTicketMutations({ userId }) {
  const queryClient = useQueryClient();
  const queryKey = helpSupportQueryKeys.tickets(userId);
  const incrementMutationCount = useHelpSupportStore(
    (state) => state.incrementMutationCount,
  );
  const decrementMutationCount = useHelpSupportStore(
    (state) => state.decrementMutationCount,
  );

  const createMutation = useMutation({
    mutationFn: (ticket) =>
      helpSupportService.createTicket({ ...ticket, userId }),
    // An offline command must fail visibly, not pause and send after reconnect.
    networkMode: "always",
    retry: false,
    onMutate: () => {
      incrementMutationCount();
    },
    onSuccess: (createdTicket) => {
      if (!isConfirmedSupportTicket(createdTicket, userId)) return;
      queryClient.setQueryData(queryKey, (current = []) => [
        createdTicket,
        ...(Array.isArray(current) ? current : []).filter(
          (ticket) =>
            isConfirmedSupportTicket(ticket, userId) &&
            String(ticket.id) !== String(createdTicket.id),
        ),
      ]);
    },
    onSettled: () => {
      decrementMutationCount();
      queryClient.invalidateQueries({ queryKey });
    },
  });

  const createTicket = useCallback(
    (ticket) => createMutation.mutateAsync(ticket),
    [createMutation],
  );

  return useMemo(
    () => ({
      createTicket,
      isMutating: createMutation.isPending,
      error: createMutation.error || null,
    }),
    [createMutation.error, createMutation.isPending, createTicket],
  );
}

export default useSupportTicketMutations;
