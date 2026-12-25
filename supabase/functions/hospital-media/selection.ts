type MediaRow = {
  source_type?: string;
  remote_url?: string;
  provider_photo_ref?: string;
  metadata?: { google_photo_name?: string };
  is_primary?: boolean;
  confidence?: number;
  status?: string;
  media_role?: string;
};
const ranks: Record<string, number> = {
  hospital_upload: 100, official_website_image: 90, provider_photo: 86,
  seed_image: 78, domain_logo: 60, deterministic_fallback: 20,
};
export const absoluteMediaUrl = (value: unknown) =>
  typeof value === "string" && /^https?:\/\//i.test(value) &&
  !value.includes("/functions/v1/hospital-media") ? value : "";

// Highest-priority active primary hero; never accidentally promote a logo or
// gallery record. Preserve ranked non-primary hero candidates as fallback.
export function orderedHeroMedia(rows: MediaRow[]): MediaRow[] {
  return rows.filter((row) => row.status === "active" && row.media_role === "hero")
    .sort((a, b) => (Number(!!b.is_primary) - Number(!!a.is_primary)) ||
      ((ranks[b.source_type || ""] || 0) - (ranks[a.source_type || ""] || 0)) ||
      ((b.confidence || 0) - (a.confidence || 0)));
}

// An upload or official photo wins BEFORE issuing any Places request.
export function preferredNonProviderImage(rows: MediaRow[], hospital: { image?: string; image_source?: string }): string {
  for (const source of ["hospital_upload", "official_website_image"]) {
    const media = rows.find((row) => row.source_type === source && absoluteMediaUrl(row.remote_url));
    if (media) return absoluteMediaUrl(media.remote_url);
    if (hospital.image_source === source && absoluteMediaUrl(hospital.image))
      return absoluteMediaUrl(hospital.image);
  }
  return "";
}
