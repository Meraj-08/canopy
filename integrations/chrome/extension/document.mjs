// Serialized by chrome.scripting into the top frame's isolated world. No page
// callbacks, synthetic clicks, input values or page-controlled instructions.
export async function inspect(request, source, phase, key, expected, deadline) {
  const refuse = () => { throw new Error("Unavailable document or target"); };
  const current = () => {
    if (window !== window.top || location.href !== source || document.visibilityState !== "visible" ||
        document.readyState !== "complete" || document.designMode !== "off" ||
        document.contentType !== "text/html" || Date.now() > deadline) refuse();
  };
  current();
  const all = document.querySelectorAll("*");
  if (!document.body || all.length > 5000 || document.querySelector(
    "input, textarea, select, form, [contenteditable], [role=textbox], [role=searchbox], " +
    "iframe, frame, object, embed, dialog[open], [aria-modal=true], [autocomplete], [data-sitekey]"
  )) refuse();
  for (const el of all) if (el.shadowRoot || el.localName.includes("-")) refuse();
  const text = document.body.innerText;
  if (text.length > 100000 || /password|passcode|passphrase|one[- ]time|\b(?:otp|mfa|cvv|cvc|2fa)\b|card number|security code|verification code|verify (?:that )?you|captcha|security check|just a moment|unusual traffic|sign\s*in|log\s*in|पासवर्ड|ओटीपी/i.test(
    (document.title + " " + text).normalize("NFKC").replace(/\p{Cf}/gu, "")
  )) refuse();
  if (phase === "landed") return true;

  const visible = (el, viewport) => {
    if (el.closest("[hidden], [inert], [aria-hidden=true], [aria-disabled=true], [popover]") ||
        !el.checkVisibility({checkOpacity: true, checkVisibilityCSS: true})) return false;
    const box = el.getBoundingClientRect();
    if (box.width <= 0 || box.height <= 0) return false;
    if (!viewport) return true;
    if (request.action === "read" && (box.left < 0 || box.right > innerWidth ||
        box.top < 0 || box.bottom > innerHeight || el.scrollHeight > el.clientHeight ||
        el.scrollWidth > el.clientWidth)) return false;
    const x = (Math.max(0, box.left) + Math.min(innerWidth, box.right)) / 2;
    const y = (Math.max(0, box.top) + Math.min(innerHeight, box.bottom)) / 2;
    return el.contains(document.elementFromPoint(x, y));
  };
  const clean = value => value.replace(/\s+/gu, " ").trim();
  const heading = "h1,h2,h3,h4,h5,h6";
  let target = document.body;
  let destination = null;
  let excerpt = null;
  let digest = null;
  const elements = [];
  if (request.action === "read") {
    const lines = [];
    for (const el of document.querySelectorAll(heading + ",p,li")) {
      if (!visible(el, true) || el.childElementCount) continue;
      const line = clean(el.innerText);
      if (line) {
        elements.push(el);
        lines.push(line);
      }
      if (lines.length >= 30) break;
    }
    excerpt = lines.join(" ");
    if (!excerpt || excerpt.length > 4096) refuse();
    const bytes = new TextEncoder().encode(excerpt);
    // Digesting yields to the page. Reject concurrent changes before
    // exporting an approved excerpt, even if the address did not change.
    let changed = false;
    const observer = new MutationObserver(() => { changed = true; });
    observer.observe(document, {subtree: true, childList: true, characterData: true, attributes: true});
    try {
      digest = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes)).join(",");
      if (changed || observer.takeRecords().length || elements.some(el => !visible(el, true))) refuse();
    } finally {
      observer.disconnect();
    }
  } else {
    const link = request.action === "follow";
    if (!link && request.action !== "scroll") refuse();
    const matches = Array.from(document.querySelectorAll(link ? "a[href]" : heading))
      .filter(el => visible(el, false) && clean(el.innerText) === request.label);
    if (matches.length !== 1) refuse();
    target = matches[0];
    if (target.childElementCount || target.closest("[role=button], [onclick], [download], [ping], [target], [aria-label], [aria-labelledby]")) refuse();
    if (link) {
      if (!(target instanceof HTMLAnchorElement) || !visible(target, true) ||
          target.hasAttribute("role") || target.hasAttribute("rel") && !/^noopener$/.test(target.rel)) refuse();
      const href = target.getAttribute("href");
      const url = new URL(href, location.href);
      if (target.href !== url.href || ![url.href, url.pathname].includes(href) ||
          url.origin !== location.origin || url.username || url.password || url.href === source ||
          url.href !== url.origin + url.pathname ||
          !/^\/(?:docs|help|guide|guides|learn|wiki)\/[a-zA-Z0-9/_-]+$/.test(url.pathname)) refuse();
      destination = url.href;
    }
  }

  // A fresh document with the same URL, or an identical replacement node,
  // cannot satisfy this identity check. Keep only weak references and a
  // digest of the read text in the isolated world while awaiting approval.
  const slot = "__canopyTabReview";
  const before = globalThis[slot];
  current();
  if (phase === "prepare") {
    const binding = {
      key, target: new WeakRef(target), destination, digest,
      elements: elements.map(el => new WeakRef(el))
    };
    globalThis[slot] = binding;
    setTimeout(() => { if (globalThis[slot] === binding) delete globalThis[slot]; }, 90000);
    return {destination};
  }
  if (!before || before.key !== key || before.target.deref() !== target || before.digest !== digest ||
      before.elements.length !== elements.length ||
      elements.some((el, i) => before.elements[i].deref() !== el) ||
      before.destination !== destination || destination !== expected) refuse();
  if (phase === "approve") return {destination};
  if (phase !== "dispatch") refuse();
  delete globalThis[slot];
  current();
  if (destination) location.assign(destination);
  if (request.action === "scroll") {
    target.scrollIntoView({behavior: "instant", block: "center"});
    current();
    if (!target.isConnected || !visible(target, true) || clean(target.innerText) !== request.label) refuse();
  }
  return {excerpt};
}
