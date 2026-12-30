// Only the narrow, non-interlaced RGBA8 canvas format used for chart review.
// No image decoder sees the URL until the complete stream has passed.
function check(ok) {
  if (!ok) throw new Error("Invalid chart rendering");
}

const table = Uint32Array.from({length: 256}, (_, value) => {
  for (let i = 0; i < 8; i++) value = (value >>> 1) ^ (value & 1 ? 0xedb88320 : 0);
  return value;
});

function crc(bytes) {
  let value = 0xffffffff;
  for (const byte of bytes) value = table[(value ^ byte) & 255] ^ (value >>> 8);
  return ~value >>> 0;
}

async function validateRows(data, width, height, live) {
  // Bound each inflater input too. A single large write could expand far
  // beyond the image before the first output size check runs.
  let offset = 0;
  const input = new ReadableStream({
    pull(controller) {
      check(live());
      if (offset === data.length) return controller.close();
      const part = data.subarray(offset, offset + 512);
      offset += part.length;
      controller.enqueue(part);
    }
  });
  const reader = input.pipeThrough(new DecompressionStream("deflate")).getReader();
  const stride = width * 4 + 1;
  let total = 0, filter;
  try {
    while (true) {
      const {done, value} = await reader.read();
      check(live());
      if (done) break;
      check(total + value.length <= stride * height);
      for (const byte of value) {
        const column = total % stride;
        if (column === 0) {
          filter = byte;
          check(filter <= 4);
        } else if (column % 4 === 0) {
          // All prior alpha samples must already be 255. Paeth therefore
          // predicts 255 if either neighbor exists, zero at the origin.
          const left = column > 4 ? 255 : 0;
          const up = total >= stride ? 255 : 0;
          const prediction = filter === 0 ? 0 : filter === 1 ? left : filter === 2 ? up :
            filter === 3 ? (left + up) >> 1 : left || up;
          check(byte === 255 - prediction);
        }
        total++;
      }
    }
    check(total === stride * height);
  } finally {
    await reader.cancel().catch(() => {});
  }
}

const prefix = "data:image/png;base64,";

function decode(source) {
  check(typeof source === "string" && source.length <= 6000000 && source.startsWith(prefix));
  const encoded = source.slice(prefix.length);
  const binary = atob(encoded);
  check(btoa(binary) === encoded && binary.startsWith("\x89PNG\r\n\x1a\n"));
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < bytes.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

export function displayDigest(source) {
  return crypto.subtle.digest("SHA-256", decode(source));
}

export async function validatePNG(source, width, height, live) {
  check(Number.isInteger(width) && Number.isInteger(height) && width > 0 && height > 0 &&
    width <= 4096 && height <= 4096 && width * height <= 1048576);
  const bytes = decode(source);
  const view = new DataView(bytes.buffer);
  const compressed = new Uint8Array(bytes.length);
  let size = 0, chunks = 0;
  for (let pos = 8; pos < bytes.length;) {
    check(++chunks <= 1024 && pos + 12 <= bytes.length);
    const length = view.getUint32(pos);
    const type = String.fromCharCode(...bytes.subarray(pos + 4, pos + 8));
    const start = pos + 8, end = start + length;
    check(end + 4 <= bytes.length && crc(bytes.subarray(pos + 4, end)) === view.getUint32(end));
    pos = end + 4;
    if (chunks === 1) {
      check(type === "IHDR" && length === 13 && view.getUint32(start) === width &&
        view.getUint32(start + 4) === height && view.getUint32(start + 8) === 0x08060000 &&
        bytes[end - 1] === 0);
    } else if (type === "sRGB" && chunks === 2) {
      check(length === 1 && bytes[start] === 0);
    } else if (type === "IDAT") {
      check(length > 0);
      compressed.set(bytes.subarray(start, end), size);
      size += length;
    } else {
      check(type === "IEND" && length === 0 && pos === bytes.length && size > 0);
      await validateRows(compressed.subarray(0, size), width, height, live);
      return crypto.subtle.digest("SHA-256", bytes);
    }
  }
  check(false);
}
