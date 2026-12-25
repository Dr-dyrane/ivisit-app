export const MAX_PHOTO_BYTES = 5 * 1024 * 1024;
export const MAX_MULTIPART_BYTES = MAX_PHOTO_BYTES + 64 * 1024;
export const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export class PhotoInputError extends Error {
  readonly status: number;
  constructor(message: string, status = 400) { super(message); this.status = status; }
}

export const isAuthorizedManager = (
  actor: { role?: string; organization_id?: string | null } | null,
  hospital: { organization_id?: string | null } | null,
) => !!actor && !!hospital && (actor.role === "admin" ||
  (actor.role === "org_admin" && !!actor.organization_id &&
    actor.organization_id === hospital.organization_id));

const matches = (bytes: Uint8Array, offset: number, signature: number[]) =>
  signature.every((value, index) => bytes[offset + index] === value);

const validDimensions = (width: number, height: number) =>
  width > 0 && height > 0 && width <= 12000 && height <= 12000 &&
  width * height <= 40_000_000;

// Validate container signatures, declared MIME, dimensions and basic framing.
// This is NOT a full decoder or malware scanner; staging must prove renderer
// behavior. Never admit SVG, HTML or arbitrary executable document types.
export function detectPhoto(bytes: Uint8Array, declaredMime: string) {
  if (bytes.length > MAX_PHOTO_BYTES) throw new PhotoInputError("Choose an image under 5 MB.", 413);
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  let mime = "";
  let ext = "";
  let dimensions = false;
  if (bytes.length >= 45 && matches(bytes, 0, [137,80,78,71,13,10,26,10]) &&
      view.getUint32(8) === 13 && matches(bytes, 12, [73,72,68,82])) {
    mime = "image/png"; ext = "png";
    let offset = 8;
    let hasData = false;
    let ended = false;
    while (offset + 12 <= bytes.length) {
      const chunkLength = view.getUint32(offset);
      const next = offset + 12 + chunkLength;
      if (next > bytes.length) break;
      if (matches(bytes, offset+4, [73,68,65,84]) && chunkLength > 0) hasData = true;
      if (matches(bytes, offset+4, [73,69,78,68])) {
        ended = chunkLength === 0 && next === bytes.length;
        break;
      }
      offset = next;
    }
    dimensions = hasData && ended && validDimensions(view.getUint32(16), view.getUint32(20));
  } else if (bytes.length >= 17 && matches(bytes, 0, [255,216,255]) &&
             matches(bytes, bytes.length - 2, [255,217])) {
    mime = "image/jpeg"; ext = "jpg";
    let offset = 2;
    while (offset + 4 <= bytes.length) {
      if (bytes[offset++] !== 255) break;
      while (bytes[offset] === 255) offset++;
      const marker = bytes[offset++];
      if (marker === 0xda || marker === 0xd9) break; // start of scan or end
      if (offset + 2 > bytes.length) break;
      const length = view.getUint16(offset);
      if (length < 2 || offset + length > bytes.length) break;
      if ([0xc0, 0xc1, 0xc2, 0xc3].includes(marker) && length >= 8) {
        dimensions = validDimensions(view.getUint16(offset + 5), view.getUint16(offset + 3));
        break;
      }
      offset += length;
    }
  } else if (bytes.length >= 30 && matches(bytes, 0, [82,73,70,70]) &&
             view.getUint32(4, true) + 8 === bytes.length &&
             matches(bytes, 8, [87,69,66,80])) {
    mime = "image/webp"; ext = "webp";
    const chunkLength = view.getUint32(16, true);
    if (20 + chunkLength <= bytes.length) {
      if (matches(bytes, 12, [86,80,56,88]) && chunkLength === 10) {
        const u24 = (offset: number) => bytes[offset] + bytes[offset+1]*256 + bytes[offset+2]*65536;
        dimensions = validDimensions(1 + u24(24), 1 + u24(27));
        // No animated WebP in a hospital hero: reject animation flag.
        if ((bytes[20] & 0x02) !== 0) dimensions = false;
      } else if (matches(bytes, 12, [86,80,56,76]) && chunkLength >= 5 && bytes[20] === 0x2f) {
        const bits = view.getUint32(21, true);
        dimensions = validDimensions(1 + (bits & 0x3fff), 1 + ((bits >>> 14) & 0x3fff));
      } else if (matches(bytes, 12, [86,80,56,32]) && chunkLength >= 10 &&
                 matches(bytes, 23, [157,1,42])) {
        dimensions = validDimensions(view.getUint16(26,true)&0x3fff, view.getUint16(28,true)&0x3fff);
      }
    }
  }
  if (!mime || !dimensions || (declaredMime && declaredMime !== mime)) {
    throw new PhotoInputError("Choose a valid JPEG, PNG, or WebP image.");
  }
  return { mime, ext };
}
// Enforce the cap even if Content-Length is absent or incorrect. Deno's
// formData parser receives only a bounded buffer, never an arbitrary stream.
export async function readPhotoForm(req: Request): Promise<FormData> {
  const contentLength = req.headers.get("content-length");
  if (contentLength && Number(contentLength) > MAX_MULTIPART_BYTES)
    throw new PhotoInputError("Choose an image under 5 MB.", 413);
  if (!req.headers.get("content-type")?.toLowerCase().startsWith("multipart/form-data;"))
    throw new PhotoInputError("Choose an image to upload.");
  const reader = req.body?.getReader();
  if (!reader) throw new PhotoInputError("Choose an image to upload.");
  const chunks: Uint8Array[] = [];
  let size = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      size += value.length;
      if (size > MAX_MULTIPART_BYTES) {
        await reader.cancel();
        throw new PhotoInputError("Choose an image under 5 MB.", 413);
      }
      chunks.push(value);
    }
  } finally { reader.releaseLock(); }
  const bytes = new Uint8Array(size);
  let offset = 0;
  for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.length; }
  try {
    return await new Response(bytes, { headers: { "content-type": req.headers.get("content-type")! } }).formData();
  } catch {
    throw new PhotoInputError("Choose a valid image.");
  }
}

export const objectPathFor = (hospitalId: string, digest: string, ext: string) =>
  `hospital-media/${hospitalId.toLowerCase()}/${digest}.${ext}`;
