/** HTTP/SQL boundary: these are domain conflicts, never fallback overwrite. */
export const FACILITY_MANUAL_REVIEW_MESSAGE = "FACILITY_IDENTITY_MANUAL_REVIEW_REQUIRED";
const MANUAL_REVIEW_CODES = new Set([
  FACILITY_MANUAL_REVIEW_MESSAGE,
  "FACILITY_PROVIDER_IDENTITY_IMMUTABLE",
  "FACILITY_OWNERSHIP_IMMUTABLE",
  "FACILITY_CREATION_MARKER_IMMUTABLE",
]);
export const isFacilityManualReviewConflict = (error: unknown): boolean => {
  const data = error as { message?: string; code?: string } | null;
  return MANUAL_REVIEW_CODES.has(String(data?.message || "").trim())
    || MANUAL_REVIEW_CODES.has(String(data?.code || "").trim());
};
