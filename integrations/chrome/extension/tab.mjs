import {displayDigest, validatePNG} from "./png.mjs";
import {inspect} from "./document.mjs";

function requireSafe(ok) {
  if (!ok) throw new Error("Tab changed or unavailable");
}

// Use the window hosting this popup. Fail closed even on missing booleans.
// activeTab supplies URL access only after the user invokes the extension.
export async function active(api, bound) {
  const win = await api.windows.getCurrent();
  requireSafe(win.type === "normal" && win.focused === true && win.incognito === false &&
    Number.isInteger(win.id) && win.id > 0);
  const tabs = await api.tabs.query({windowId: win.id, active: true});
  const t = tabs[0];
  requireSafe(tabs.length === 1 && t.active === true && t.incognito === false &&
    t.windowId === win.id && Number.isInteger(t.id) && t.id > 0 &&
    t.status === "complete" && !t.pendingUrl && !t.discarded &&
    typeof t.url === "string" && t.url.length <= 512 &&
    /^https:\/\/[a-z0-9.-]+\/[a-zA-Z0-9/_-]*$/.test(t.url));
  const url = new URL(t.url);
  requireSafe(url.href === t.url && url.hostname.includes(".") &&
    !/^(?:[0-9.]+|.*\.(?:local|internal|localhost))$/.test(url.hostname));
  const identity = {window: win.id, tab: t.id, url: t.url};
  if (bound) requireSafe(bound.window === win.id && bound.tab === t.id && bound.url === t.url);
  return identity;
}

// One popup owns one immutable PNG. Keep it outside every serialized binding.
export class ChartPreview {
  #frozen;

  async check(phase, {preview, intrinsic}, live) {
    const {width, height} = intrinsic;
    if (phase === "prepare") {
      requireSafe(!this.#frozen);
      const digest = await validatePNG(preview, width, height, live);
      requireSafe(live() && !this.#frozen);
      this.#frozen = {preview, width, height, digest};
    } else {
      const frozen = this.#frozen;
      requireSafe(frozen && frozen.preview === preview && frozen.width === width && frozen.height === height);
    }
  }

  async verifyDecoded(image) {
    const frozen = this.#frozen;
    this.verifyDisplay(image);
    const digest = new Uint8Array(await displayDigest(image.currentSrc));
    const expected = new Uint8Array(frozen.digest);
    requireSafe(this.#frozen === frozen && digest.every((byte, i) => byte === expected[i]));
    this.verifyDisplay(image);
  }

  verifyDisplay(image) {
    const frozen = this.#frozen;
    requireSafe(frozen && image.src === frozen.preview && image.currentSrc === frozen.preview &&
      image.naturalWidth === frozen.width && image.naturalHeight === frozen.height);
  }

  get source() { return this.#frozen?.preview; }
  clear() { this.#frozen = undefined; }
}

export async function probe(api, request, bound, phase, key, live, deadline = Date.now() + 4000, preview) {
  const current = await active(api, bound);
  requireSafe(live() && Date.now() <= deadline);
  const target = bound.document ? {tabId: bound.tab, documentIds: [bound.document]} :
    {tabId: bound.tab, frameIds: [0]};
  const results = await api.scripting.executeScript({
    target, world: "ISOLATED", func: inspect,
    args: [request, current.url, phase, key, bound.destination ?? null, deadline]
  });
  const frame = results[0];
  requireSafe(live() && results.length === 1 && frame.frameId === 0 &&
    typeof frame.documentId === "string" && frame.documentId.length > 0 &&
    (!bound.document || frame.documentId === bound.document) && frame.result !== undefined);
  if (phase !== "dispatch" || request.action !== "follow") await active(api, current);
  requireSafe(live());
  if (request.action === "chart") {
    const chart = frame.result?.chart;
    // Only the existing selection UUID and CSS geometry may enter the port.
    const geometry = ["x", "y", "width", "height", "viewportWidth", "viewportHeight"];
    requireSafe(typeof chart?.id === "string" &&
      /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/.test(chart.id) &&
      Object.keys(chart).length === geometry.length + 1 && geometry.every(k => Number.isFinite(chart[k])) &&
      Date.now() <= deadline && (phase === "prepare" ||
      JSON.stringify(chart) === JSON.stringify(bound.chart)));
    await preview.check(phase, frame.result, () => live() && Date.now() <= deadline);
    if (phase === "prepare") await active(api, current);
    requireSafe(live() && Date.now() <= deadline);
    return {...current, document: frame.documentId, destination: null, chart};
  }
  if (phase === "landed") {
    requireSafe(frame.result === true);
    return {...current, document: frame.documentId};
  }
  if (phase === "dispatch") {
    requireSafe(request.action === "read" ? typeof frame.result?.excerpt === "string" : frame.result?.excerpt === null);
    return frame.result.excerpt;
  }
  requireSafe(request.action === "follow" ? typeof frame.result?.destination === "string" : frame.result?.destination === null);
  return {...current, document: frame.documentId, destination: frame.result.destination};
}
