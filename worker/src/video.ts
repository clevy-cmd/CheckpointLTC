// Read MP4/QuickTime duration without scanning the whole file.
// Leave unknown or broken files for manual review.
export function movieDuration(bytes: Uint8Array): number | null {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  let atoms = 0;
  const typeAt = (at: number) => String.fromCharCode(...bytes.subarray(at, at + 4));
  function walk(start: number, end: number, depth: number): number | null {
    if (depth > 3) return null;
    for (let at = start; at + 8 <= end;) {
      if (++atoms > 2048) return null;
      let size = view.getUint32(at);
      let header = 8;
      if (size === 1) {
        if (at + 16 > end) return null;
        const extended = view.getBigUint64(at + 8);
        if (extended > BigInt(end - at)) return null;
        size = Number(extended);
        header = 16;
      } else if (size === 0) size = end - at;
      if (size < header || at + size > end) return null;
      const type = typeAt(at + 4);
      const payload = at + header;
      if (type === "mvhd") {
        const version = bytes[payload];
        const required = version === 0 ? 20 : version === 1 ? 32 : Infinity;
        if (payload + required > at + size) return null;
        const scale = view.getUint32(payload + (version === 0 ? 12 : 20));
        const duration = version === 0 ? view.getUint32(payload + 16) : Number(view.getBigUint64(payload + 24));
        const seconds = duration / scale;
        return scale > 0 && Number.isFinite(seconds) && seconds > 0 ? seconds : null;
      }
      if (type === "moov") {
        const found = walk(payload, at + size, depth + 1);
        if (found !== null) return found;
      }
      at += size;
    }
    return null;
  }
  return walk(0, bytes.byteLength, 0);
}
