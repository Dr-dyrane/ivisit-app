// Source proposal: Edge must be deployed and proved before enabling final retirement.
type DiscoveryClient = {
  rpc: (name: string, args: Record<string, unknown>) => PromiseLike<{ data: unknown; error?: unknown }>;
};

// Retain no unchecked rows on lookup failure. Batches remain bounded, and all
// rows are checked again at response time because persistence may have raced.
export const withoutRetiredProviderRows = async <T extends Record<string, unknown>>(
  supabaseClient: DiscoveryClient,
  rows: T[],
): Promise<T[]> => {
  if (!rows.length) return [];
  const kept: T[] = [];
  try {
    for (let start = 0; start < rows.length; start += 250) {
      const batch = rows.slice(start, start + 250);
      const candidates = batch.map((row) => ({
        id: typeof row.id === "string" ? row.id : null,
        place_id: typeof row.place_id === "string" ? row.place_id : null,
        name: typeof row.name === "string" ? row.name : null,
        address: typeof row.address === "string" ? row.address : null,
      }));
      const { data, error } = await supabaseClient.rpc("retired_provider_discovery_ordinals", { candidates });
      if (error || !Array.isArray(data) || data.some((value) =>
        !Number.isInteger(value) || value < 1 || value > batch.length
      )) throw new Error("Retirement identity lookup failed");
      const denied = new Set(data);
      batch.forEach((row, index) => {
        if (!denied.has(index + 1)) kept.push(row);
      });
    }
    return kept;
  } catch {
    // Do not return potentially rediscovered retired provider identities.
    return [];
  }
};
