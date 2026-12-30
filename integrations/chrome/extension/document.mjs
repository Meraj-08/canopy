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
  const slot = "__canopyTabReview";
  const before = globalThis[slot];
  let chart, preview, intrinsic;
  if (request.action === "chart") {
    const matches = Array.from(document.querySelectorAll("img"))
      .filter(el => clean(el.alt) === request.label);
    if (!request.label || matches.length !== 1 || matches[0].alt !== request.label) refuse();
    target = matches[0];
    if (!(target instanceof HTMLImageElement) || !target.isConnected || !target.complete ||
        !(target.naturalWidth > 0 && target.naturalHeight > 0) || !visible(target, true) ||
        target.closest("picture, a, button, [role], [onclick], [srcset], [usemap], [ismap], [aria-label], [aria-labelledby]") ||
        target.crossOrigin !== null || target.currentSrc !== target.src || document.getAnimations().length) refuse();
    // The review shows a viewport border box. Reject layouts where that box
    // can describe a different region even when every coordinate is unchanged.
    const image = window.getComputedStyle(target);
    if (image.objectFit !== "fill" || image.content !== "normal" ||
        ![image.paddingTop, image.paddingRight, image.paddingBottom, image.paddingLeft,
          image.borderTopWidth, image.borderRightWidth, image.borderBottomWidth, image.borderLeftWidth,
          image.borderTopLeftRadius, image.borderTopRightRadius,
          image.borderBottomLeftRadius, image.borderBottomRightRadius].every(value => value === "0px")) refuse();
    const ancestors = new Set();
    for (let el = target; el; el = el.parentElement) {
      ancestors.add(el);
      const style = el === target ? image : window.getComputedStyle(el);
      if (style.opacity !== "1" || style.mixBlendMode !== "normal" || style.clip !== "auto" ||
          (el !== target && (style.overflowX !== "visible" || style.overflowY !== "visible"))) refuse();
      if (![style.filter, style.maskImage ?? style.webkitMaskImage, style.transform, style.rotate, style.translate, style.scale, style.clipPath]
          .every(value => value === "none")) refuse();
    }
    const resource = new URL(target.currentSrc);
    if (resource.origin !== location.origin || resource.href !== resource.origin + resource.pathname ||
        !/^\/[a-zA-Z0-9/_-]+\.jpe?g$/i.test(resource.pathname)) refuse();

    const {left: x, top: y, width, height} = target.getBoundingClientRect();
    const geometry = [x, y, width, height, innerWidth, innerHeight, window.scrollX, window.scrollY,
      window.screenX, window.screenY, window.outerWidth, window.outerHeight, window.devicePixelRatio,
      window.visualViewport?.scale, window.visualViewport?.offsetLeft, window.visualViewport?.offsetTop];
    if (!geometry.every(Number.isFinite) || window.visualViewport.scale !== 1 ||
        x < 0 || y < 0 || x + width > innerWidth || y + height > innerHeight) refuse();
    for (const dx of [0.01, 0.99]) for (const dy of [0.01, 0.99]) {
      if (document.elementFromPoint(x + width * dx, y + height * dy) !== target) refuse();
    }
    // Hit testing misses pointer-events:none overlays. Conservatively refuse
    // overlapping boxes (even behind the image) and generated content.
    for (const el of all) {
      for (const pseudo of ["::before", "::after"]) {
        if (!["none", "normal"].includes(window.getComputedStyle(el, pseudo).content)) refuse();
      }
      if (ancestors.has(el)) continue;
      const box = el.getBoundingClientRect();
      if (box.right > x && box.left < x + width && box.bottom > y && box.top < y + height) refuse();
    }

    // Draw only the loaded element at intrinsic size. A tainted read throws.
    // This PNG stays in the extension, never in the native chart binding.
    const w = target.naturalWidth, h = target.naturalHeight;
    if (w > 4096 || h > 4096 || w * h > 1048576) refuse();
    const canvas = document.createElement("canvas");
    canvas.width = w;
    canvas.height = h;
    const context = canvas.getContext("2d");
    context.drawImage(target, 0, 0, w, h);
    const pixels = context.getImageData(0, 0, w, h).data;
    for (let i = 3; i < pixels.length; i += 4) if (pixels[i] !== 255) refuse();
    intrinsic = {width: w, height: h};
    preview = canvas.toDataURL("image/png");
    if (!preview.startsWith("data:image/png;base64,") || preview.length > 6000000) refuse();
    digest = JSON.stringify([resource.href, target.naturalWidth, target.naturalHeight, geometry]);
    chart = {id: phase === "prepare" ? crypto.randomUUID() : before?.chart?.id,
      x, y, width, height, viewportWidth: innerWidth, viewportHeight: innerHeight};
  } else if (request.action === "read") {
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
  current();
  if (phase === "prepare") {
    const binding = {
      key, chart, target: new WeakRef(target), destination, digest,
      elements: elements.map(el => new WeakRef(el))
    };
    before?.disconnect?.();
    if (chart) {
      const invalidate = () => {
        if (globalThis[slot] === binding) delete globalThis[slot];
        binding.disconnect();
      };
      const observer = new MutationObserver(invalidate);
      observer.observe(document, {subtree: true, childList: true, characterData: true, attributes: true});
      const events = ["pagehide", "resize", "scroll", "visibilitychange", "load"];
      for (const event of events) window.addEventListener(event, invalidate, true);
      binding.disconnect = () => {
        observer.disconnect();
        for (const event of events) window.removeEventListener(event, invalidate, true);
      };
      setTimeout(invalidate, 90000);
    }
    globalThis[slot] = binding;
    if (!chart) setTimeout(() => { if (globalThis[slot] === binding) delete globalThis[slot]; }, 90000);
    return {destination, chart, preview, intrinsic};
  }
  if (!before || before.key !== key || before.target.deref() !== target || before.digest !== digest ||
      before.elements.length !== elements.length ||
      elements.some((el, i) => before.elements[i].deref() !== el) ||
      before.destination !== destination || destination !== expected) refuse();
  if (phase === "approve") return {destination, chart, preview, intrinsic};
  if (phase !== "dispatch") refuse();
  delete globalThis[slot];
  before.disconnect?.();
  current();
  if (destination) location.assign(destination);
  if (request.action === "scroll") {
    target.scrollIntoView({behavior: "instant", block: "center"});
    current();
    if (!target.isConnected || !visible(target, true) || clean(target.innerText) !== request.label) refuse();
  }
  return {excerpt, chart, preview, intrinsic};
}
