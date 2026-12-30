import { useAtom, useAtomValue, useSetAtom } from "jotai";
import { commitFlowAtom } from "../../../../atoms/commitAtoms";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { useAuth } from "../../../../contexts/AuthContext";
// PULLBACK NOTE: Phase 5d — raw trip reads moved off EmergencyContext
// OLD: useEmergency() for activeAmbulanceTrip/activeBedBooking/pendingApproval/setPendingApproval
// NEW: direct useEmergencyTripStore() selectors
import { useEmergency } from "../../../../contexts/EmergencyContext";
import { useEmergencyTripStore } from "../../../../stores/emergencyTripStore";
import { usePreferences } from "../../../../contexts/PreferencesContext";
import { useToast } from "../../../../contexts/ToastContext";
import { useEmergencyContactsStore } from "../../../../stores/emergencyContactsStore";
import { selectReachableEmergencyContacts } from "../../../../stores/emergencyContactsSelectors";
import { useEmergencyRequests } from "../../../../hooks/emergency/useEmergencyRequests";
import { useInvalidateActiveTrip } from "../../../../hooks/emergency/useActiveTripQuery";
import { useRequestFlow } from "../../../../hooks/emergency/useRequestFlow";
import { useMedicalProfile } from "../../../../hooks/user/useMedicalProfile";
import { database, StorageKeys } from "../../../../database";
import { demoEcosystemService } from "../../../../services/demoEcosystemService";
import { paymentService } from "../../../../services/paymentService";
import { serviceCostService } from "../../../../services/serviceCostService";
import { augmentEmergencyCostForCheckout } from "../../../../services/pricingService";
import { confirmSavedCardPayment } from "../../../../services/stripeSavedCardConfirmation";
import {
  normalizeApiErrorMessage,
  waitForMinimumPending,
} from "../../../../utils/ui/apiInteractionFeedback";
import {
  estimatedCostAtom,
  isLoadingCostAtom,
  isSubmittingPaymentAtom,
  paymentErrorMessageAtom,
  paymentInfoMessageAtom,
  paymentSubmissionStateAtom,
  selectedPaymentMethodObjectAtom,
} from "../../../../atoms/paymentAtoms";
import { MAP_COMMIT_PAYMENT_COPY } from "./mapCommitPayment.content";
import {
  buildAmbulanceCommitRequest,
  buildBedCommitRequest,
  buildCommitPaymentCompletionPayload,
  buildCommitPaymentDistanceKm,
  buildPendingApprovalState,
  normalizeCommitPaymentCost,
  parseCommitPaymentAmount,
} from "./mapCommitPayment.helpers";
import {
  applyBillingQuoteToCost,
  buildQuotedMoneyLabel,
} from "../../../../utils/billingQuotePresentation";
import { useBillingQuoteQuery } from "../../../../hooks/payment/useBillingQuoteQuery";
// PULLBACK NOTE: UX-D D-3 — payment methods migrated to TanStack Query
// OLD: refreshPaymentMethodSnapshot() imperative fetch in useMapCommitPaymentController
// NEW: usePaymentMethodsQuery() — TanStack Query with automatic refetch on invalidation
import { usePaymentMethodsQuery, useInvalidatePaymentMethods } from "../../../../hooks/payment/usePaymentMethodsQuery";
// PULLBACK NOTE: UX-D D-5 — wallet balance migrated to TanStack Query
// OLD: paymentService.getWalletBalance() imperative call inside refreshPaymentMethodSnapshot
// NEW: useWalletBalanceQuery() — TanStack Query; eligibility filter walletBalance >= checkoutTotal preserved
import { useWalletBalanceQuery, useInvalidateWalletBalance } from "../../../../hooks/payment/useWalletBalanceQuery";
import {
  MAP_COMMIT_PAYMENT_METHOD_KINDS,
  MAP_COMMIT_PAYMENT_TRANSACTION_STATES,
  canResumeCanonicalPaymentRetry,
  createCanonicalPaymentRetry,
  createCommitPaymentSubmissionState,
  getCommitPaymentRequestIdentifiers,
  isCommitPaymentDismissibleState,
  isCommitPaymentFailureState,
  isCommitPaymentIdleState,
  requiresSignedCardConfirmation,
  requiresWalletSettlement,
  reconcileCanonicalPaymentTotal,
  validateCommitPaymentSubmitContract,
} from "./mapCommitPayment.transaction";

export function useMapCommitPaymentController({
  hospital,
  transport,
  room = null,
  payload = null,
  currentLocation = null,
  isBedFlow = false,
  isCombinedFlow = false,
  hasRoomSelection = false,
  selectionHeaderLabel = "Selected service",
  roomTitle = "Bed reservation",
  transportTitle = "Transport",
  requestVerb = "dispatch",
  paymentUnsupportedMessage = "Payment is not ready yet.",
  onConfirm,
}) {
  const { user } = useAuth();
  const { showToast } = useToast();
  const { preferences } = usePreferences();
  const { profile: medicalProfile } = useMedicalProfile();
  const { createRequest, updateRequest, updateTriage, setRequestStatus } =
    useEmergencyRequests();
  const invalidateActiveTrip = useInvalidateActiveTrip();
  const {
    hospitals,
    selectedSpecialty,
    startAmbulanceTrip,
    startBedBooking,
    clearSelectedHospital,
    effectiveDemoModeEnabled,
  } = useEmergency();
  // PULLBACK NOTE: Phase 5d — raw trip objects + setPendingApproval from Zustand store directly
  // OLD: destructured from useEmergency() — context re-rendered all subscribers on every trip update
  // NEW: surgical store selectors — scoped re-renders only
  const activeAmbulanceTrip = useEmergencyTripStore(
    (s) => s.activeAmbulanceTrip,
  );
  const activeBedBooking = useEmergencyTripStore((s) => s.activeBedBooking);
  const pendingApproval = useEmergencyTripStore((s) => s.pendingApproval);
  const setPendingApproval = useEmergencyTripStore((s) => s.setPendingApproval);
  const setClearCommitFlowAtom = useSetAtom(commitFlowAtom);
  const clearCommitFlow = () => setClearCommitFlowAtom(null);
  const emergencyContacts = useEmergencyContactsStore(
    selectReachableEmergencyContacts,
  );

  const { handleRequestInitiated, handleRequestComplete } = useRequestFlow({
    createRequest,
    updateRequest,
    updateTriage,
    setRequestStatus,
    startAmbulanceTrip,
    startBedBooking,
    clearSelectedHospital,
    user,
    preferences,
    medicalProfile,
    emergencyContacts,
    hospitals,
    selectedSpecialty,
    requestHospitalId: hospital?.id || null,
    selectedHospital: hospital || null,
    activeAmbulanceTrip,
    activeBedBooking,
    pendingApproval,
    currentRoute: null,
    effectiveDemoModeEnabled,
    onRequestComplete: () => {},
  });

  // PULLBACK NOTE: PT-D — wire controller to paymentAtoms (Jotai L5)
  // OLD: useState for every piece — no persistence across sheet remount, no layer compliance
  // NEW: atoms own submission state, cost state, feedback strings — survive collapse/remount
  const [submissionState, setSubmissionState] = useAtom(
    paymentSubmissionStateAtom,
  );
  // PULLBACK NOTE: UX-D D-6 — isSubmitting is now derived from submissionState.kind (read-only)
  // isSubmitting = processing_payment || finalizing_dispatch || waiting_approval (PT-C lock preserved)
  const isSubmitting = useAtomValue(isSubmittingPaymentAtom);
  const [errorMessage, setErrorMessage] = useAtom(paymentErrorMessageAtom);
  const [infoMessage, setInfoMessage] = useAtom(paymentInfoMessageAtom);
  const [estimatedCost, setEstimatedCost] = useAtom(estimatedCostAtom);
  const [isLoadingCost, setIsLoadingCost] = useAtom(isLoadingCostAtom);

  // PULLBACK NOTE: HR-C fix — migrate from useState(null) to Jotai atom (L5).
  // OLD: useState(null) — reset to null on every sheet remount → user re-selects card after collapse.
  // NEW: selectedPaymentMethodObjectAtom — survives remount; reset on unmount in cleanup effect.
  const [selectedPaymentMethod, setSelectedPaymentMethod] = useAtom(
    selectedPaymentMethodObjectAtom,
  );
  // PULLBACK NOTE: PT-D (violation 3) — selectedPaymentMethodRef assigned inline; useEffect sync removed
  const selectedPaymentMethodRef = useRef(null);
  selectedPaymentMethodRef.current = selectedPaymentMethod;
  const cardOrgId = hospital?.organization_id || hospital?.organizationId;
  const cardScope = JSON.stringify([user?.id, hospital?.id, cardOrgId]);
  const [readyCardScope, setReadyCardScope] = useState(null);
  const cardsReady = !!user?.id && readyCardScope === cardScope;
  const paymentMethodsRefreshRef = useRef(0);
  // PULLBACK NOTE: PT-B — totalCostValueRef breaks the refreshPaymentMethodSnapshot → totalCostValue
  // closure dep chain that caused 2–4 reload churn (defect PT-1, class 2.13).
  // OLD: totalCostValue in useCallback dep array → new fn ref → useEffect re-fires refresh on every cost update
  // NEW: ref always current → useCallback stable → no extra refresh on cost change
  const totalCostValueRef = useRef(null);
  // PULLBACK NOTE: PT-B2 — stable refs for loadCost effect; prevents re-fire on prop object identity churn
  // OLD: hospital, currentLocation, room, transport as direct deps → new object ref every render → loadCost re-fires → isLoadingCost flicker
  // NEW: refs always current; effect deps are scalar IDs only
  const hospitalRef = useRef(hospital);
  hospitalRef.current = hospital;
  const currentLocationRef = useRef(currentLocation);
  currentLocationRef.current = currentLocation;
  const roomRef = useRef(room);
  roomRef.current = room;
  const transportRef = useRef(transport);
  transportRef.current = transport;
  const submitLockRef = useRef(false);
  const autoApprovalTimeoutRef = useRef(null);
  const isMountedRef = useRef(true);
  // PULLBACK NOTE: PT-C — awaitingApprovalRef tracks whether we are in the WAITING_APPROVAL window
  // OLD: isSubmitting reset to false in finally's return path, making CTA re-pressable during approval wait
  // NEW: ref prevents isSubmitting reset until approval resolves (DISPATCHED/FAILED/PAYMENT_DECLINED)
  const awaitingApprovalRef = useRef(false);
  const canonicalPaymentRetryRef = useRef(null);
  const [isRefreshingPaymentMethods, setIsRefreshingPaymentMethods] =
    useState(false);
  const [paymentMethodsSnapshotReady, setPaymentMethodsSnapshotReady] =
    useState(false);
  const [paymentMethodsRefreshKey, setPaymentMethodsRefreshKey] = useState(0);

  // PULLBACK NOTE: PT-D — seed estimatedCost atom from pricingSnapshot on first mount if atom is empty
  // Runs synchronously before first render paint; no effect needed
  const _seedCost = useMemo(() => {
    if (estimatedCost === null && payload?.pricingSnapshot) {
      const seeded = normalizeCommitPaymentCost(
        payload.pricingSnapshot,
        hasRoomSelection ? room : transport,
        selectionHeaderLabel,
      );
      if (seeded) setEstimatedCost(seeded);
    }
    return null;
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  const totalCostValue =
    estimatedCost?.totalCost ?? estimatedCost?.total_cost ?? null;
  // PULLBACK NOTE: PT-B — keep ref in sync with state for use inside refreshPaymentMethodSnapshot
  totalCostValueRef.current = totalCostValue;
  const { data: costQuote } = useBillingQuoteQuery({
    amount: totalCostValue,
    sourceCurrency: estimatedCost?.currency || "USD",
    preferences,
    enabled: Number.isFinite(totalCostValue) && totalCostValue >= 0,
  });
  // UX-D D-3 — TanStack Query for raw payment methods (invalidation target)
  // refreshPaymentMethodSnapshot continues to serve the business-logic layer (eligibility, wallet synthesis)
  // until D-5 wallet migration completes; invalidatePaymentMethods is wired here to drive cache-first refresh.
  const { data: rawPaymentMethodsData } = usePaymentMethodsQuery();
  const invalidatePaymentMethods = useInvalidatePaymentMethods();
  // UX-D D-5 — wallet balance from TanStack cache; safety invariant: walletBalance >= checkoutTotal preserved in eligibility filter
  const { data: walletBalanceData } = useWalletBalanceQuery();
  const invalidateWalletBalance = useInvalidateWalletBalance();

  const displayEstimatedCost = useMemo(
    () => applyBillingQuoteToCost(estimatedCost, costQuote),
    [costQuote, estimatedCost],
  );
  const totalCostLabel = Number.isFinite(totalCostValue)
    ? buildQuotedMoneyLabel({
        amount: totalCostValue,
        currency: estimatedCost?.currency || "USD",
        quote: costQuote,
      })
    : null;

  useEffect(() => {
    // PULLBACK NOTE: PT-D — seed submissionState atom with correct controller shape on mount
    // atom default shape differs from createCommitPaymentSubmissionState (display/dismissible vs displayId/requestId)
    setSubmissionState(
      createCommitPaymentSubmissionState(
        MAP_COMMIT_PAYMENT_TRANSACTION_STATES.IDLE,
      ),
    );
    return () => {
      isMountedRef.current = false;
      submitLockRef.current = false;
      if (autoApprovalTimeoutRef.current) {
        clearTimeout(autoApprovalTimeoutRef.current);
        autoApprovalTimeoutRef.current = null;
      }
      // PULLBACK NOTE: PT-D — reset ephemeral atoms on unmount so stale state does not bleed
      // into next sheet open. WAITING_APPROVAL and above are intentionally NOT reset here
      // (awaitingApprovalRef guards the CTA; atom persists through collapse for remount lock).
      // PULLBACK NOTE: HR-C — reset selected payment method on unmount so a different
      // hospital's sheet doesn't inherit the previous selection.
      setSelectedPaymentMethod(null);
      setErrorMessage("");
      setInfoMessage("");
      setIsLoadingCost(false);
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  const setTransactionState = useCallback((kind, meta = {}) => {
    if (!isMountedRef.current) return;
    setSubmissionState(createCommitPaymentSubmissionState(kind, meta));
  }, []);

  const demoCashOnly = useMemo(
    () =>
      demoEcosystemService.shouldSimulatePayments({
        hospital,
        demoModeEnabled: effectiveDemoModeEnabled,
      }),
    [effectiveDemoModeEnabled, hospital],
  );

  const refreshPaymentMethodSnapshot = useCallback(
    async ({ preferredMethod = null } = {}) => {
      const refreshId = paymentMethodsRefreshRef.current + 1;
      paymentMethodsRefreshRef.current = refreshId;
      setReadyCardScope(null);
      setIsRefreshingPaymentMethods(true);
      setPaymentMethodsSnapshotReady(false);

      try {
        if (!user?.id) {
          if (paymentMethodsRefreshRef.current !== refreshId) return;
          setSelectedPaymentMethod(null);
          setPaymentMethodsSnapshotReady(true);
          return;
        }

        const [methods, wallet, cachedDefault, allowCards] = await Promise.all([
          paymentService.getPaymentMethods(),
          paymentService.getWalletBalance(),
          database.read(StorageKeys.DEFAULT_PAYMENT_METHOD),
          demoCashOnly ? false : paymentService.checkCardEligibility(hospital?.id),
        ]);
        if (paymentMethodsRefreshRef.current !== refreshId) return;

        // PULLBACK NOTE: PT-B — read cost from ref (always current) instead of closed-over state value
        // OLD: const checkoutTotal = Number(totalCostValue || 0);
        // NEW: read from ref — stable callback, no dep on totalCostValue
        const checkoutTotal = Number(totalCostValueRef.current || 0);
        const walletBalance = Number(wallet?.balance || 0);
        const walletMethod = {
          id: "wallet_internal",
          type: "wallet",
          brand: "iVisit Balance",
          last4: walletBalance.toFixed(2),
          is_wallet: true,
          balance: walletBalance,
          currency: wallet?.currency || "USD",
          is_default: false,
        };
        const cashMethod = {
          id: "cash_payment",
          type: "cash",
          brand: "Cash",
          last4: "Payment",
          is_cash: true,
          is_default: false,
        };

        let cashEligible = demoCashOnly || !isBedFlow;
        if (!demoCashOnly && hospital?.id && checkoutTotal > 0) {
          try {
            cashEligible = await paymentService.checkCashEligibility({
              hospitalId: hospital.id,
              serviceType: isBedFlow ? "bed" : "ambulance",
              bedType: room?.room_type || room?.title || null,
              expectedTotal: checkoutTotal,
              ambulanceType:
                transport?.tierKey ||
                transport?.service_type ||
                transport?.serviceType ||
                null,
              distanceKm: buildCommitPaymentDistanceKm(
                hospital,
                currentLocation,
                transport,
              ),
            });
          } catch {
            cashEligible = false;
          }
        }
        if (paymentMethodsRefreshRef.current !== refreshId) return;

        setReadyCardScope(allowCards ? cardScope : null);

        const finalMethods = demoCashOnly
          ? [
              cashMethod,
              walletMethod,
              ...(Array.isArray(methods) ? methods : []),
            ]
          : [
              walletMethod,
              cashMethod,
              ...(Array.isArray(methods) ? methods : []),
            ];
        const availableMethods = finalMethods.filter((method) => {
          if (!method || (!method.is_wallet && !method.is_cash && !allowCards)) return false;
          if (demoCashOnly && !method.is_cash) return false;
          if (method.is_wallet && checkoutTotal > 0) {
            return walletBalance >= checkoutTotal;
          }
          if (method.is_cash && !demoCashOnly) {
            return cashEligible;
          }
          return true;
        });
        const currentMethod =
          preferredMethod || selectedPaymentMethodRef.current || null;
        const selectedMatch = currentMethod
          ? availableMethods.find((method) => method.id === currentMethod.id)
          : null;
        const cachedMatch = cachedDefault?.id
          ? availableMethods.find((method) => method.id === cachedDefault.id)
          : null;
        const dbDefault = availableMethods.find((method) => method.is_default);
        const defaultMethod =
          (demoCashOnly
            ? availableMethods.find((method) => method.is_cash)
            : null) ||
          selectedMatch ||
          cachedMatch ||
          dbDefault ||
          availableMethods[0] ||
          null;

        setSelectedPaymentMethod(defaultMethod);
        setPaymentMethodsSnapshotReady(true);
        setPaymentMethodsRefreshKey((key) => key + 1);
      } catch (error) {
        if (paymentMethodsRefreshRef.current !== refreshId) return;
        console.warn(
          "[MapCommitPayment] payment method refresh failed:",
          error,
        );
        setSelectedPaymentMethod(null);
        setPaymentMethodsSnapshotReady(true);
        setPaymentMethodsRefreshKey((key) => key + 1);
      } finally {
        if (paymentMethodsRefreshRef.current === refreshId) {
          setIsRefreshingPaymentMethods(false);
        }
      }
    },
    [
      // PULLBACK NOTE: PT-B — totalCostValue removed from deps (now read from totalCostValueRef inside callback)
      // OLD: demoCashOnly, hospital?.id, hospital?.organizationId, hospital?.organization_id, totalCostValue, user?.id
      // NEW: totalCostValue removed — ref is always current, no stale closure, no churn
      demoCashOnly,
      cardScope,
      hospital?.id,
      isBedFlow,
      room?.room_type,
      room?.title,
      transport?.tierKey,
      transport?.service_type,
      transport?.serviceType,
      currentLocation?.latitude,
      currentLocation?.longitude,
      user?.id,
    ],
  );

  useEffect(() => {
    setPaymentMethodsSnapshotReady(false);
    void refreshPaymentMethodSnapshot();
  }, [refreshPaymentMethodSnapshot]);

  useEffect(() => {
    let cancelled = false;

    const loadCost = async () => {
      // PULLBACK NOTE: PT-B2 — read from refs inside effect (always current, no stale closure)
      const h = hospitalRef.current;
      const loc = currentLocationRef.current;
      const r = roomRef.current;
      const t = transportRef.current;

      if (!h?.id) return;

      setIsLoadingCost(true);
      setErrorMessage("");
      setInfoMessage("");

      try {
        let checkoutCost = null;
        if (!isCombinedFlow && !isBedFlow) {
          const distanceKm = buildCommitPaymentDistanceKm(h, loc, t);
          const nextCost = await serviceCostService.calculateEmergencyCost(
            "ambulance",
            {
              distance: distanceKm,
              hospitalId: h.id,
              ambulanceType:
                // A legacy pricing row can be generically typed "ambulance"
                // while the selected card represents ALS/CCT. Preserve the
                // selected tier for the server quote and final request.
                t?.tierKey || t?.service_type || t?.serviceType || null,
              requireServerQuote: true,
            },
          );
          if (cancelled) return;
          checkoutCost = await augmentEmergencyCostForCheckout(nextCost, {
            hospitalId: h.id,
            serviceType: "ambulance",
          });
        } else if (isBedFlow) {
          const roomAmount =
            parseCommitPaymentAmount(r?.priceText) ??
            parseCommitPaymentAmount(r?.price);
          const baseCost =
            payload?.pricingSnapshot ||
            (Number.isFinite(roomAmount)
              ? {
                  totalCost: roomAmount,
                  breakdown: [
                    {
                      name: roomTitle,
                      type: "service",
                      cost: roomAmount,
                    },
                  ],
                }
              : null);
          checkoutCost = baseCost
            ? await augmentEmergencyCostForCheckout(baseCost, {
                hospitalId: h.id,
                serviceType: "bed",
              })
            : null;
        } else {
          const transportAmount =
            parseCommitPaymentAmount(t?.priceText) ??
            parseCommitPaymentAmount(t?.price);
          const roomAmount =
            parseCommitPaymentAmount(r?.priceText) ??
            parseCommitPaymentAmount(r?.price);
          const combinedBreakdown = [
            Number.isFinite(transportAmount)
              ? {
                  name: transportTitle,
                  type: "service",
                  cost: transportAmount,
                }
              : null,
            Number.isFinite(roomAmount)
              ? {
                  name: roomTitle,
                  type: "service",
                  cost: roomAmount,
                }
              : null,
          ].filter(Boolean);
          const combinedSubtotal = combinedBreakdown.reduce(
            (sum, item) => sum + Number(item.cost || 0),
            0,
          );
          const baseCost =
            combinedBreakdown.length > 0
              ? {
                  totalCost: combinedSubtotal,
                  breakdown: combinedBreakdown,
                }
              : null;
          checkoutCost = baseCost
            ? await augmentEmergencyCostForCheckout(baseCost, {
                hospitalId: h.id,
                serviceType: "ambulance",
              })
            : null;
        }
        if (cancelled) return;
        const normalized = normalizeCommitPaymentCost(
          checkoutCost,
          isBedFlow || isCombinedFlow ? r || t : null,
          selectionHeaderLabel,
        );
        setEstimatedCost(normalized);
        if (!normalized) {
          setInfoMessage(MAP_COMMIT_PAYMENT_COPY.COST_ERROR);
        } else if (isCombinedFlow) {
          setInfoMessage(paymentUnsupportedMessage);
        }
      } catch (_error) {
        if (cancelled) return;
        setEstimatedCost(
          (currentCost) =>
            currentCost ||
            normalizeCommitPaymentCost(
              null,
              isBedFlow || isCombinedFlow
                ? roomRef.current
                : null,
              selectionHeaderLabel,
            ),
        );
        setInfoMessage(MAP_COMMIT_PAYMENT_COPY.COST_ERROR);
      } finally {
        if (!cancelled) setIsLoadingCost(false);
      }
    };

    void loadCost();

    return () => {
      cancelled = true;
    };
  }, [
    // PULLBACK NOTE: PT-B2 — scalar IDs only; object refs (hospital, transport, room, currentLocation) replaced with refs above
    // OLD: currentLocation, hospital, room, transport — unstable object references → re-fires on every parent render
    // NEW: hospital?.id, transport?.id, room?.id, currentLocation lat/lng scalars → stable identity checks
    hospital?.id,
    transport?.id,
    transport?.service_type,
    transport?.routeDistanceKm,
    room?.id,
    isBedFlow,
    isCombinedFlow,
    payload?.pricingSnapshot,
    paymentUnsupportedMessage,
    roomTitle,
    selectionHeaderLabel,
    transportTitle,
    currentLocation?.latitude,
    currentLocation?.longitude,
  ]);

  const clearFeedback = useCallback(() => {
    setErrorMessage("");
    setInfoMessage("");
  }, []);

  const handlePaymentMethodSelect = useCallback((method) => {
    // PULLBACK NOTE: PT-B — removed refreshPaymentMethodSnapshot call on method select (defect PT-8)
    // OLD: setPaymentMethodsSnapshotReady(false); void refreshPaymentMethodSnapshot({ preferredMethod: method });
    // NEW: set state only — wallet/cash eligibility already evaluated in loaded snapshot; no refetch needed
    if (method && !method.is_wallet && !method.is_cash && !cardsReady) return;
    setSelectedPaymentMethod(method);
    setErrorMessage("");
  }, [cardsReady]);

  const isIdleState = isCommitPaymentIdleState(submissionState);
  const canDismissStatusState = isCommitPaymentDismissibleState(
    submissionState,
    {
      isSubmitting,
    },
  );
  const isFailureState = isCommitPaymentFailureState(submissionState);
  const isPaymentMethodSnapshotPending =
    isIdleState && (!paymentMethodsSnapshotReady || isRefreshingPaymentMethods);

  const handleSubmit = useCallback(async () => {
    if (!isIdleState) {
      if (canDismissStatusState) {
        onConfirm?.();
      }
      return;
    }

    const stripePaymentMethodId = selectedPaymentMethod
      ? paymentService.getStripePaymentMethodId(selectedPaymentMethod)
      : null;
    const submitContract = validateCommitPaymentSubmitContract({
      hospital,
      paymentMethodsSnapshotReady,
      isRefreshingPaymentMethods,
      selectedPaymentMethod,
      isCombinedFlow,
      paymentUnsupportedMessage,
      stripePaymentMethodId,
      totalCostValue,
      demoCashOnly,
    });

    if (!submitContract.ok) {
      if (submitContract.level === "info") {
        setInfoMessage(submitContract.message);
        setErrorMessage("");
      } else {
        setErrorMessage(submitContract.message);
        setInfoMessage("");
      }
      if (submitContract.level !== "info") {
        showToast(submitContract.message, submitContract.level || "error");
      }
      return;
    }

    const isCardSelected = requiresSignedCardConfirmation(
      submitContract.methodKind,
    );
    const isWalletSelected = requiresWalletSettlement(
      submitContract.methodKind,
    );
    const isCashSelected =
      submitContract.methodKind === MAP_COMMIT_PAYMENT_METHOD_KINDS.CASH;
    const retryContext = {
      userId: user?.id || null,
      hospitalId: hospital?.id || null,
      serviceType: isBedFlow ? "bed" : "ambulance",
      methodKind: submitContract.methodKind,
    };
    const pendingCanonicalRetry = canonicalPaymentRetryRef.current;

    if (
      pendingCanonicalRetry &&
      !canResumeCanonicalPaymentRetry(pendingCanonicalRetry, retryContext)
    ) {
      const nextMessage =
        "A payment is already pending for this request. Return to its original service and payment type to continue.";
      setErrorMessage(nextMessage);
      setInfoMessage("");
      showToast(nextMessage, "error");
      return;
    }

    // PULLBACK NOTE: OTA1 E4 -- lock acquired after every synchronous guard above
    // OLD: lock taken before the canonical-retry mismatch guard, whose early return
    //      skipped finally and left submitLockRef stuck true (pay CTA bricked until unmount)
    // NEW: guards return lock-free (same placement grammar as the submitContract guard);
    //      release stays single-owner in finally
    if (submitLockRef.current) return;
    submitLockRef.current = true;

    // UX-D D-6: isSubmitting derived from state machine; PROCESSING_PAYMENT / WAITING_APPROVAL drives UI lock
    setErrorMessage("");
    setInfoMessage("");
    const pendingStartedAt = Date.now();
    let transactionRequestIds = { displayId: null, requestId: null };
    setTransactionState(
      MAP_COMMIT_PAYMENT_TRANSACTION_STATES.PROCESSING_PAYMENT,
      transactionRequestIds,
    );

    try {
      if (isCardSelected && (!cardsReady ||
          !await paymentService.checkCardEligibility(hospital?.id))) {
        setReadyCardScope(null);
        setSelectedPaymentMethod(null);
        setTransactionState(MAP_COMMIT_PAYMENT_TRANSACTION_STATES.FAILED, transactionRequestIds);
        const reason = "Card payment is unavailable here. Choose another available method.";
        setErrorMessage(reason);
        showToast(reason, "error");
        return;
      }
      let chargeOrganizationId = null;
      if (isCardSelected || isWalletSelected) {
        chargeOrganizationId = await paymentService.resolveChargeOrganizationId(
          hospital?.organization_id || hospital?.organizationId || null,
        );
        if (!chargeOrganizationId) {
          const nextMessage =
            "Payment is unavailable for this hospital right now.";
          setTransactionState(
            MAP_COMMIT_PAYMENT_TRANSACTION_STATES.FAILED,
            transactionRequestIds,
          );
          setErrorMessage(nextMessage);
          showToast(nextMessage, "error");
          return;
        }
      }

      const initiatedRequest = pendingCanonicalRetry
        ? pendingCanonicalRetry.initiatedRequest
        : isBedFlow
          ? buildBedCommitRequest({
              hospital,
              room,
              paymentMethod: selectedPaymentMethod,
              pricingSnapshot: estimatedCost,
              currentLocation,
              triageCheckin: payload?.triageDraft || null,
              triageSnapshot: payload?.triageSnapshot || null,
            })
          : buildAmbulanceCommitRequest({
              hospital,
              transport,
              paymentMethod: selectedPaymentMethod,
              pricingSnapshot: estimatedCost,
              currentLocation,
              triageCheckin: payload?.triageDraft || null,
              triageSnapshot: payload?.triageSnapshot || null,
            });
      if (isBedFlow && isCashSelected && !demoCashOnly && !pendingCanonicalRetry &&
          !(await paymentService.checkCashEligibility({
            hospitalId: initiatedRequest.hospitalId,
            serviceType: "bed",
            bedType: initiatedRequest.bedType,
            expectedTotal: Number(totalCostValue),
          }))) {
        const reason = "Cash is unavailable for this room at the displayed price. Review the room or choose another payment method.";
        setTransactionState(MAP_COMMIT_PAYMENT_TRANSACTION_STATES.FAILED, transactionRequestIds);
        setErrorMessage(reason);
        showToast(reason, "error");
        return;
      }
      const initiationResult = pendingCanonicalRetry
        ? pendingCanonicalRetry.initiationResult
        : await handleRequestInitiated(initiatedRequest);
      if (!pendingCanonicalRetry) {
        await waitForMinimumPending(pendingStartedAt);
      }

      if (!initiationResult?.ok) {
        const nextMessage = normalizeApiErrorMessage(
          initiationResult?.reason,
          `Could not submit ${requestVerb}.`,
        );
        setTransactionState(
          MAP_COMMIT_PAYMENT_TRANSACTION_STATES.FAILED,
          transactionRequestIds,
        );
        setErrorMessage(nextMessage);
        showToast(nextMessage, "error");
        return;
      }

      initiatedRequest._realId =
        initiationResult.requestId || initiatedRequest.requestId;
      initiatedRequest._displayId =
        initiationResult.displayId || initiatedRequest.requestId;
      transactionRequestIds = getCommitPaymentRequestIdentifiers(
        initiationResult,
        initiatedRequest,
      );

      const canonicalTotalContract = reconcileCanonicalPaymentTotal({
        quotedTotal: totalCostValue,
        canonicalTotal: initiationResult.canonicalTotal,
        costSnapshot: estimatedCost,
        currency: initiationResult.currency || estimatedCost?.currency || "USD",
      });
      const canonicalPricing =
        initiationResult?.pricing && typeof initiationResult.pricing === "object"
          ? initiationResult.pricing
          : null;
      const settlementCost = canonicalTotalContract.costSnapshot
        ? {
            ...canonicalTotalContract.costSnapshot,
            ...(canonicalPricing || {}),
            pricingSource:
              initiationResult?.pricingSource ||
              canonicalPricing?.pricing_source ||
              null,
            pricingIsFallback:
              initiationResult?.pricingIsFallback === true ||
              canonicalPricing?.pricing_is_fallback === true,
            totalCost: canonicalTotalContract.canonicalTotal,
            total_cost: canonicalTotalContract.canonicalTotal,
          }
        : estimatedCost;
      if (canonicalTotalContract.canonicalTotal != null) {
        initiatedRequest.pricingSnapshot = settlementCost;
        setEstimatedCost(settlementCost);
      }
      if (
        (isCardSelected || isWalletSelected) &&
        canonicalTotalContract.ok !== true
      ) {
        if (canonicalTotalContract.hasMismatch) {
          canonicalPaymentRetryRef.current = createCanonicalPaymentRetry({
            ...retryContext,
            initiatedRequest,
            initiationResult,
            settlementCost,
          });
        }
        const nextMessage = canonicalTotalContract.hasMismatch
          ? "The provider price changed. Review the updated total, then confirm again."
          : "The provider could not confirm the payment total. Try again.";
        setTransactionState(
          canonicalTotalContract.hasMismatch
            ? MAP_COMMIT_PAYMENT_TRANSACTION_STATES.IDLE
            : MAP_COMMIT_PAYMENT_TRANSACTION_STATES.FAILED,
          transactionRequestIds,
        );
        setErrorMessage(nextMessage);
        showToast(nextMessage, "error");
        return;
      }

      canonicalPaymentRetryRef.current = null;

      clearCommitFlow?.();

      // PULLBACK NOTE: OTA1 E5 -- settlement-timeout recovery. When the awaited
      // settlement wait times out the sheet moves to dismissible SETTLEMENT_PENDING
      // and this watch keeps polling server truth in the background. A late success
      // runs the same tracking handoff grammar as the demo cash auto-approval
      // recovery below: handleRequestComplete -> invalidateActiveTrip ->
      // DISPATCHED -> success toast -> onConfirm.
      const watchPendingSettlement = (settlementRequestId, cashWindow = 0) => {
        void paymentService
          .waitForEmergencyPaymentSettlement(settlementRequestId, {
            timeoutMs: 60000,
            pollIntervalMs: cashWindow > 1 ? 5000 : 2000,
          })
          .then(async (lateSettlement) => {
            // A dispatcher can still be waiting for a fresh driver location.
            // Extend only the cash status read. Never resubmit a request or payment.
            if (cashWindow > 1) {
              // Realtime can promote this exact request and clear pending before the poll returns.
              const trips = useEmergencyTripStore.getState();
              const current = trips.pendingApproval ||
                (isBedFlow ? trips.activeBedBooking : trips.activeAmbulanceTrip);
              const currentId = current?.id || current?._realId || current?.requestId;
              if (!isMountedRef.current || !awaitingApprovalRef.current || currentId !== settlementRequestId) return;
            }
            if (cashWindow && lateSettlement?.code === "SETTLEMENT_TIMEOUT") {
              if (!isMountedRef.current || !awaitingApprovalRef.current) return;
              if (cashWindow < 3) {
                watchPendingSettlement(settlementRequestId, cashWindow + 1);
              } else {
                showToast("Approval is taking longer. Reopen the app to check this request before trying again.", "info");
              }
              return;
            }
            if (!lateSettlement?.success) {
              if (lateSettlement?.code === "PAYMENT_DECLINED") {
                setTransactionState(
                  MAP_COMMIT_PAYMENT_TRANSACTION_STATES.PAYMENT_DECLINED,
                  transactionRequestIds,
                );
                if (isMountedRef.current) {
                  // OTA1 E5 review -- clear the SETTLEMENT_PENDING info line; leaving
                  // "Payment was received" beside a declined result is contradictory
                  // money copy (error wins the render, but the atom persists).
                  setInfoMessage("");
                  setErrorMessage(MAP_COMMIT_PAYMENT_COPY.PAYMENT_DECLINED_MESSAGE);
                  showToast(
                    MAP_COMMIT_PAYMENT_COPY.PAYMENT_DECLINED_MESSAGE,
                    "error",
                  );
                }
              }
              return;
            }
            const lateCompletionPayload = buildCommitPaymentCompletionPayload({
              initiatedRequest,
              result: {
                ...initiationResult,
                request: lateSettlement.request || null,
                requestId:
                  lateSettlement.request?.id || initiationResult.requestId,
                displayId:
                  lateSettlement.request?.display_id ||
                  initiationResult.displayId,
                estimatedArrival:
                  lateSettlement.request?.estimated_arrival ||
                  initiationResult.estimatedArrival,
              },
              hospital,
            });
            await handleRequestComplete(lateCompletionPayload);
            await invalidateActiveTrip();
            awaitingApprovalRef.current = false;
            setPendingApproval?.(null);
            // OTA1 E5 review -- the SETTLEMENT_PENDING info line ("Dispatch is still
            // finalizing") must not survive under the DISPATCHED card. This is the only
            // DISPATCHED path reached with an info message already set.
            if (isMountedRef.current) {
              setInfoMessage("");
            }
            setTransactionState(
              MAP_COMMIT_PAYMENT_TRANSACTION_STATES.DISPATCHED,
              {
                displayId: lateCompletionPayload.displayId,
                requestId: lateCompletionPayload.requestId,
              },
            );
            showToast(
              isBedFlow
                ? "Payment received. Booking is live."
                : "Payment received. Dispatching now.",
              "success",
            );
            setTimeout(() => {
              if (isMountedRef.current) {
                onConfirm?.();
              }
            }, 800);
          })
          .catch(() => null);
      };

      if (isCashSelected && initiationResult.requiresApproval) {
        const pendingApprovalState = buildPendingApprovalState({
          initiatedRequest,
          result: initiationResult,
          hospital,
        });
        setPendingApproval?.(pendingApprovalState);
        // PULLBACK NOTE: PT-C — set awaitingApprovalRef before setTransactionState so finally block sees it immediately
        awaitingApprovalRef.current = true;
        setTransactionState(
          MAP_COMMIT_PAYMENT_TRANSACTION_STATES.WAITING_APPROVAL,
          transactionRequestIds,
        );
        showToast("Waiting for hospital approval.", "info");
        const approvalRequestId =
          pendingApprovalState.id ||
          pendingApprovalState._realId ||
          initiationResult.requestId ||
          null;
        if (
          pendingApprovalState.demoAutoApprove &&
          pendingApprovalState.paymentId &&
          approvalRequestId
        ) {
          autoApprovalTimeoutRef.current = setTimeout(() => {
            autoApprovalTimeoutRef.current = null;
            void paymentService
              .requestDemoCashAutoApproval(
                pendingApprovalState.paymentId,
                approvalRequestId,
              )
              .then((approvalResponse) => {
                const approvalResult = approvalResponse?.result || {};
                const approvedCompletionPayload =
                  buildCommitPaymentCompletionPayload({
                    initiatedRequest,
                    result: {
                      ...initiationResult,
                      ...approvalResult,
                      requestId: initiationResult.requestId,
                      displayId: initiationResult.displayId,
                    },
                    hospital,
                  });
                return handleRequestComplete(approvedCompletionPayload).then(
                  () => approvedCompletionPayload,
                );
              })
              .then(async (approvedCompletionPayload) => {
                await invalidateActiveTrip();
                awaitingApprovalRef.current = false;
                setPendingApproval?.(null);
                setTransactionState(
                  MAP_COMMIT_PAYMENT_TRANSACTION_STATES.DISPATCHED,
                  {
                    displayId: approvedCompletionPayload.displayId,
                    requestId: approvedCompletionPayload.requestId,
                  },
                );
                showToast("Provider confirmed the cash handoff.", "success");
                setTimeout(() => {
                  if (isMountedRef.current) {
                    onConfirm?.();
                  }
                }, 800);
              })
              .catch(async (error) => {
                const recoveredSettlement = await paymentService
                  .waitForEmergencyPaymentSettlement(approvalRequestId, {
                    timeoutMs: 8000,
                    pollIntervalMs: 900,
                  })
                  .catch(() => null);

                if (recoveredSettlement?.success) {
                  const recoveredCompletionPayload =
                    buildCommitPaymentCompletionPayload({
                      initiatedRequest,
                      result: {
                        ...initiationResult,
                        request: recoveredSettlement.request || null,
                        requestId:
                          recoveredSettlement.request?.id ||
                          initiationResult.requestId,
                        displayId:
                          recoveredSettlement.request?.display_id ||
                          initiationResult.displayId,
                        estimatedArrival:
                          recoveredSettlement.request?.estimated_arrival ||
                          initiationResult.estimatedArrival,
                      },
                      hospital,
                    });
                  await handleRequestComplete(recoveredCompletionPayload);
                  await invalidateActiveTrip();
                  awaitingApprovalRef.current = false;
                  setPendingApproval?.(null);
                  setTransactionState(
                    MAP_COMMIT_PAYMENT_TRANSACTION_STATES.DISPATCHED,
                    {
                      displayId: recoveredCompletionPayload.displayId,
                      requestId: recoveredCompletionPayload.requestId,
                    },
                  );
                  showToast("Provider confirmed the cash handoff.", "success");
                  setTimeout(() => {
                    if (isMountedRef.current) {
                      onConfirm?.();
                    }
                  }, 800);
                  return;
                }

                awaitingApprovalRef.current = false;
                const nextMessage = normalizeApiErrorMessage(
                  error?.message,
                  "Hospital approval is still pending.",
                );
                if (isMountedRef.current) {
                  setErrorMessage(nextMessage);
                  showToast(nextMessage, "error");
                }
              });
          }, 2600);
        } else if (approvalRequestId) {
          // Real cash approval is completed by the organization in Console. Keep
          // this mounted handoff watching canonical payment/request truth so the
          // patient enters tracking without needing to reload the map.
          watchPendingSettlement(approvalRequestId, 1);
        }
        return;
      }

      if (isWalletSelected) {
        setTransactionState(
          MAP_COMMIT_PAYMENT_TRANSACTION_STATES.PROCESSING_PAYMENT,
          transactionRequestIds,
        );

        const walletResult = await paymentService.processWalletPayment(
          initiationResult.requestId,
          chargeOrganizationId,
          settlementCost,
        );
        await Promise.allSettled([
          invalidateWalletBalance(),
          invalidatePaymentMethods(),
        ]);
        setTransactionState(
          MAP_COMMIT_PAYMENT_TRANSACTION_STATES.FINALIZING_DISPATCH,
          transactionRequestIds,
        );
        const settlementResult =
          await paymentService.waitForEmergencyPaymentSettlement(
            initiationResult.requestId,
          );

        if (!settlementResult?.success) {
          // PULLBACK NOTE: OTA1 E5 review -- declined is not pending. Mirror the card
          // branch's PAYMENT_DECLINED pre-check so the SETTLEMENT_PENDING copy
          // ("Payment went through") is never shown for a declined wallet settlement.
          if (settlementResult?.code === "PAYMENT_DECLINED") {
            setTransactionState(
              MAP_COMMIT_PAYMENT_TRANSACTION_STATES.PAYMENT_DECLINED,
              transactionRequestIds,
            );
            setErrorMessage(MAP_COMMIT_PAYMENT_COPY.PAYMENT_DECLINED_MESSAGE);
            showToast(
              MAP_COMMIT_PAYMENT_COPY.PAYMENT_DECLINED_MESSAGE,
              "error",
            );
            return;
          }

          // PULLBACK NOTE: OTA1 E5 -- timeout must not strand a non-dismissible
          // FINALIZING_DISPATCH sheet after money moved
          // OLD: state stayed finalizing_dispatch (isSubmitting=true, no close control)
          // NEW: surface server truth, unlock dismissal, keep settlement watch alive
          await invalidateActiveTrip();
          setTransactionState(
            MAP_COMMIT_PAYMENT_TRANSACTION_STATES.SETTLEMENT_PENDING,
            transactionRequestIds,
          );
          setInfoMessage("Wallet payment is still finalizing dispatch.");
          showToast("Wallet payment is still finalizing dispatch.", "info");
          watchPendingSettlement(initiationResult.requestId);
          return;
        }

        const completionPayload = buildCommitPaymentCompletionPayload({
          initiatedRequest,
          result: {
            ...initiationResult,
            ...walletResult,
            request: settlementResult.request || walletResult?.request || null,
            requestId:
              settlementResult.request?.id || initiationResult.requestId,
            displayId:
              settlementResult.request?.display_id || initiationResult.displayId,
          },
          hospital,
        });
        await handleRequestComplete(completionPayload);
        await invalidateActiveTrip();
        setTransactionState(MAP_COMMIT_PAYMENT_TRANSACTION_STATES.DISPATCHED, {
          displayId: completionPayload.displayId,
          requestId: completionPayload.requestId,
        });
        showToast(
          isBedFlow
            ? "Wallet payment received. Booking is live."
            : "Wallet payment received. Dispatching now.",
          "success",
        );
        setTimeout(() => {
          if (isMountedRef.current) {
            onConfirm?.();
          }
        }, 800);
        return;
      }

      if (isCardSelected) {
        setTransactionState(
          MAP_COMMIT_PAYMENT_TRANSACTION_STATES.PROCESSING_PAYMENT,
          transactionRequestIds,
        );

        try {
          const paymentIntent =
            await paymentService.createEmergencyCardPaymentIntent(
              initiationResult.requestId,
              chargeOrganizationId,
              settlementCost,
              selectedPaymentMethod,
            );

          await confirmSavedCardPayment(
            paymentIntent.clientSecret,
            paymentIntent.stripePaymentMethodId || stripePaymentMethodId,
          );
        } catch (paymentError) {
          const settlementAfterConfirmError = await paymentService
            .waitForEmergencyPaymentSettlement(initiationResult.requestId, {
              timeoutMs: 6000,
              pollIntervalMs: 900,
            })
            .catch(() => null);

          if (
            settlementAfterConfirmError?.success === false &&
            settlementAfterConfirmError?.code === "PAYMENT_DECLINED"
          ) {
            setTransactionState(
              MAP_COMMIT_PAYMENT_TRANSACTION_STATES.PAYMENT_DECLINED,
              transactionRequestIds,
            );
            setErrorMessage(MAP_COMMIT_PAYMENT_COPY.PAYMENT_DECLINED_MESSAGE);
            showToast(
              MAP_COMMIT_PAYMENT_COPY.PAYMENT_DECLINED_MESSAGE,
              "error",
            );
            return;
          }

          const nextMessage = normalizeApiErrorMessage(
            paymentError?.message,
            "Could not confirm card payment.",
          );
          setTransactionState(
            MAP_COMMIT_PAYMENT_TRANSACTION_STATES.FAILED,
            transactionRequestIds,
          );
          setErrorMessage(nextMessage);
          showToast(nextMessage, "error");
          return;
        }

        setTransactionState(
          MAP_COMMIT_PAYMENT_TRANSACTION_STATES.FINALIZING_DISPATCH,
          transactionRequestIds,
        );

        const settlementResult =
          await paymentService.waitForEmergencyPaymentSettlement(
            initiationResult.requestId,
          );

        if (!settlementResult?.success) {
          if (settlementResult?.code === "PAYMENT_DECLINED") {
            setTransactionState(
              MAP_COMMIT_PAYMENT_TRANSACTION_STATES.PAYMENT_DECLINED,
              transactionRequestIds,
            );
            setErrorMessage(MAP_COMMIT_PAYMENT_COPY.PAYMENT_DECLINED_MESSAGE);
            showToast(
              MAP_COMMIT_PAYMENT_COPY.PAYMENT_DECLINED_MESSAGE,
              "error",
            );
            return;
          }

          // PULLBACK NOTE: OTA1 E5 -- same timeout recovery as the wallet branch:
          // dismissible SETTLEMENT_PENDING + background settlement watch
          await invalidateActiveTrip();
          setTransactionState(
            MAP_COMMIT_PAYMENT_TRANSACTION_STATES.SETTLEMENT_PENDING,
            transactionRequestIds,
          );
          setInfoMessage("Payment was received. Dispatch is still finalizing.");
          showToast(
            "Payment was received. Dispatch is still finalizing.",
            "info",
          );
          watchPendingSettlement(initiationResult.requestId);
          return;
        }

        const completionPayload = buildCommitPaymentCompletionPayload({
          initiatedRequest,
          result: {
            ...initiationResult,
            request: settlementResult?.request || null,
            requestId:
              settlementResult?.request?.id || initiationResult.requestId,
            displayId:
              settlementResult?.request?.display_id ||
              initiationResult.displayId,
            estimatedArrival:
              settlementResult?.request?.estimated_arrival ||
              initiationResult.estimatedArrival,
          },
          hospital,
        });
        await handleRequestComplete(completionPayload);
        await invalidateActiveTrip();
        setTransactionState(MAP_COMMIT_PAYMENT_TRANSACTION_STATES.DISPATCHED, {
          displayId: completionPayload.displayId,
          requestId: completionPayload.requestId,
        });
        showToast(
          isBedFlow
            ? "Payment received. Booking is live."
            : "Payment received. Dispatching now.",
          "success",
        );
        setTimeout(() => {
          if (isMountedRef.current) {
            onConfirm?.();
          }
        }, 800);
        return;
      }

      const completionPayload = buildCommitPaymentCompletionPayload({
        initiatedRequest,
        result: initiationResult,
        hospital,
      });
      await handleRequestComplete(completionPayload);
      await invalidateActiveTrip();
      setTransactionState(MAP_COMMIT_PAYMENT_TRANSACTION_STATES.DISPATCHED, {
        displayId: completionPayload.displayId,
        requestId: completionPayload.requestId,
      });
      showToast(
        isBedFlow
          ? "Booking request submitted."
          : "Dispatch request submitted.",
        "success",
      );
      setTimeout(() => {
        if (isMountedRef.current) {
          onConfirm?.();
        }
      }, 800);
    } catch (error) {
      const nextMessage = normalizeApiErrorMessage(
        error?.message,
        `Could not submit ${requestVerb}.`,
      );
      setTransactionState(MAP_COMMIT_PAYMENT_TRANSACTION_STATES.FAILED, {
        displayId: transactionRequestIds.displayId,
        requestId: transactionRequestIds.requestId,
      });
      setErrorMessage(nextMessage);
      showToast(nextMessage, "error");
    } finally {
      submitLockRef.current = false;
      // PULLBACK NOTE: PT-C — skip isSubmitting reset while WAITING_APPROVAL window is open
      // PULLBACK NOTE: UX-D D-6 — isSubmitting is now derived; no manual reset needed
      // setTransactionState(FAILED/DISPATCHED) will cause isSubmittingPaymentAtom to return false automatically
    }
  }, [
    clearCommitFlow,
    currentLocation,
    demoCashOnly,
    cardsReady,
    handleRequestComplete,
    handleRequestInitiated,
    hospital,
    invalidateActiveTrip,
    invalidatePaymentMethods,
    invalidateWalletBalance,
    isBedFlow,
    isCombinedFlow,
    isIdleState,
    isRefreshingPaymentMethods,
    canDismissStatusState,
    onConfirm,
    payload?.triageDraft,
    payload?.triageSnapshot,
    paymentMethodsSnapshotReady,
    paymentUnsupportedMessage,
    requestVerb,
    room,
    selectedPaymentMethod,
    setPendingApproval,
    setTransactionState,
    showToast,
    totalCostValue,
    transport,
    estimatedCost,
  ]);

  return {
    user,
    demoCashOnly,
    cardsReady,
    selectedPaymentMethod: cardsReady || selectedPaymentMethod?.is_wallet || selectedPaymentMethod?.is_cash ? selectedPaymentMethod : null,
    totalCostValue,
    totalCostLabel,
    costQuote,
    isRefreshingPaymentMethods,
    paymentMethodsSnapshotReady,
    paymentMethodsRefreshKey,
    estimatedCost,
    displayEstimatedCost,
    isLoadingCost,
    isSubmitting,
    errorMessage,
    infoMessage,
    submissionState,
    isIdleState,
    canDismissStatusState,
    isFailureState,
    isPaymentMethodSnapshotPending,
    clearFeedback,
    handlePaymentMethodSelect,
    handleSubmit,
  };
}

export default useMapCommitPaymentController;
