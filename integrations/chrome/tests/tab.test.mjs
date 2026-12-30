import {crc32, deflateSync} from "node:zlib";
import test from "node:test";
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {active, probe, ChartPreview} from "../extension/tab.mjs";

const source = "https://library.example/docs/start";
const destination = "https://library.example/docs/maps";
const follow = {action: "follow", label: "Maps"};
const read = {action: "read"};
const scroll = {action: "scroll", label: "Maps"};

// Synthetic DOM with identity, visibility, link resolution and readback.
// Use the exact isolated-world function supplied to executeScript.
function fixture(t) {
  const win = {type: "normal", id: 3, focused: true, incognito: false};
  const tab = {windowId: 3, id: 7, incognito: false, active: true, status: "complete", url: source};
  const sent = [];
  class Anchor {
    href = destination;
    innerText = "Maps";
    childElementCount = 0;
    localName = "a";
    getAttribute(name) { if (name === "href") return this.href; }
    hasAttribute() { return false; }
    closest() { return null; }
    checkVisibility() { return true; }
    getBoundingClientRect() { return {left: 0, top: 0, right: 50, bottom: 50, width: 50, height: 50}; }
    contains(el) { return this === el; }
    scrollIntoView() { sent.push("scroll"); }
    isConnected = true;
  }
  const node = new Anchor();
  const nodes = [node];
  const doc = {
    title: "Library", designMode: "off", readyState: "complete", visibilityState: "visible",
    contentType: "text/html", body: {innerText: "Library Maps"},
    querySelectorAll: () => nodes, querySelector: () => null, elementFromPoint: () => nodes[0]
  };
  const location = {href: source, origin: new URL(source).origin, assign: url => sent.push(url)};
  const browser = {top: null};
  browser.top = browser;
  Object.assign(globalThis, {
    MutationObserver: class {
      observe() {}
      takeRecords() { return doc.changed ? [{}] : []; }
      disconnect() {}
    },
    document: doc, window: browser, location, HTMLAnchorElement: Anchor, innerWidth: 200, innerHeight: 300
  });
  t.mock.timers.enable({apis: ["setTimeout"]});
  t.after(() => {
    for (const key of ["MutationObserver","window","document","location","HTMLAnchorElement","innerWidth","innerHeight","__canopyTabReview"])
      delete globalThis[key];
  });
  let documentId = "30519c30-7536-4a81-bf10-510715c38d01";
  let live = true;
  const api = {
    windows: {getCurrent: async () => win},
    tabs: {query: async () => [tab]},
    scripting: {executeScript: async ({target, world, func, args}) => {
      assert.equal(target.tabId, tab.id);
      assert.equal(world, "ISOLATED");
      if (target.documentIds) assert.deepEqual(target.documentIds, [documentId]);
      else assert.deepEqual(target.frameIds, [0]);
      return [{frameId: 0, documentId, result: await func(...args)}];
    }}
  };
  const initial = {window: 3, tab: 7, url: source};
  const preview = new ChartPreview();
  function run(action, phase, bound = initial, deadline) {
    return probe(api, action, bound, phase, "key", () => live, deadline, preview);
  }
  return {win, tab, sent, node, nodes, doc, location, api, run, Anchor,
    replace: () => { documentId = "aa73f370-03f4-463b-b2ed-384dcbd96920"; },
    stop: () => { live = false; }};
}

test("only explicit activeTab, scripting and native messaging", () => {
  const manifest = JSON.parse(readFileSync(new URL("../extension/manifest.json", import.meta.url)));
  assert.deepEqual(manifest.permissions, ["activeTab", "scripting", "nativeMessaging"]);
  assert.equal(manifest.incognito, "not_allowed");
  for (const key of ["host_permissions", "content_scripts", "background", "externally_connectable"])
    assert.equal(manifest[key], undefined);
});

test("only one focused, normal non-private tab with an exact HTTPS URL", async t => {
  const f = fixture(t);
  for (const [obj, changes] of [
    [f.win, {focused: false, incognito: true, type: "popup", id: 8}],
    [f.tab, {incognito: undefined, active: false, windowId: 10, pendingUrl: source, status: "loading"}]
  ]) {
    for (const [key, value] of Object.entries(changes)) {
      const old = obj[key];
      obj[key] = value;
      await assert.rejects(active(f.api));
      obj[key] = old;
    }
  }
  for (const url of ["chrome://settings/", "http://host.example/", "https://127.0.0.1/",
                     source + "?password=secret", "https://a:b@host.example/"]) {
    f.tab.url = url;
    await assert.rejects(active(f.api));
  }
});

test("same-origin direct navigation consumes the exact target once without click", async t => {
  const f = fixture(t);
  const bound = await f.run(follow, "prepare");
  assert.equal(bound.destination, destination);
  assert.deepEqual(await f.run(follow, "approve", bound), bound);
  assert.deepEqual(f.sent, []);
  await f.run(follow, "dispatch", bound);
  await assert.rejects(f.run(follow, "dispatch", bound));
  assert.deepEqual(f.sent, [destination]);
  f.replace();
  f.tab.url = f.location.href = destination;
  const landed = await f.run(follow, "landed", {window: 3, tab: 7, url: destination});
  assert.notEqual(landed.document, bound.document);
});

for (const phase of ["approve", "dispatch"]) {
  test("rejects identity, target, privacy and consent changes at " + phase, async t => {
    for (const change of [
      f => f.tab.id++, f => f.win.id = f.tab.windowId = 4, f => f.win.focused = false,
      f => f.tab.incognito = true, f => f.win.incognito = true, f => f.replace(),
      f => f.tab.url += "s", f => f.location.href += "s", f => f.doc.visibilityState = "hidden",
      f => f.nodes.push(new f.Anchor()), f => f.nodes[0] = new f.Anchor(),
      f => f.node.innerText = "Maps!", f => f.node.href += "s",
      f => f.node.hasAttribute = name => name === "role", f => f.node.closest = () => ({}),
      f => f.doc.querySelector = () => ({}), f => f.doc.title = "Verify you are human",
      f => f.doc.body.innerText = "Password", f => f.stop()
    ]) {
      await t.test(change.toString(), async sub => {
        const f = fixture(sub);
        const bound = await f.run(follow, "prepare");
        if (phase === "dispatch") await f.run(follow, "approve", bound);
        change(f);
        await assert.rejects(f.run(follow, phase, bound));
        assert.deepEqual(f.sent, []);
      });
    }
  });
}

test("no cross-site, non-document, ambiguous, hidden, framed or credential candidates", async t => {
  const f = fixture(t);
  for (const url of ["https://other.example/docs/next", "https://library.example:444/docs/next",
                     "javascript:void(0)", destination + "?a=b", source, "https://library.example/delete"]) {
    f.node.href = url;
    await assert.rejects(f.run(follow, "prepare"));
  }
  f.node.href = destination;
  f.node.checkVisibility = () => false;
  await assert.rejects(f.run(follow, "prepare"));
  f.doc.querySelector = selector => {
    assert.match(selector, /input/);
    assert.match(selector, /iframe/);
    assert.match(selector, /form/);
    return {};
  };
  await assert.rejects(f.run(read, "prepare"));
});

test("visible read returns display text only after dispatch, stale excerpt refused", async t => {
  const f = fixture(t);
  const bound = await f.run(read, "prepare");
  assert.equal(JSON.stringify(bound).includes("Maps"), false);
  await f.run(read, "approve", bound);
  assert.equal(JSON.stringify(globalThis.__canopyTabReview).includes("Maps"), false);
  f.doc.changed = true;
  await assert.rejects(f.run(read, "dispatch", bound));
  f.doc.changed = false;
  f.nodes[0] = new f.Anchor();
  await assert.rejects(f.run(read, "dispatch", bound));
  f.nodes[0] = f.node;
  f.node.innerText = "Delete everything";
  await assert.rejects(f.run(read, "dispatch", bound));
  const fresh = await f.run(read, "prepare");
  await f.run(read, "approve", fresh);
  assert.equal(await f.run(read, "dispatch", fresh), "Delete everything");
  assert.deepEqual(f.sent, []);
});

test("scroll verifies heading and refuses expired or missing script acknowledgement", async t => {
  const f = fixture(t);
  const bound = await f.run(scroll, "prepare");
  await f.run(scroll, "approve", bound);
  await assert.rejects(f.run(scroll, "dispatch", bound, Date.now() - 1));
  await f.run(scroll, "dispatch", bound);
  assert.deepEqual(f.sent, ["scroll"]);
  f.api.scripting.executeScript = async () => [{frameId: 0, documentId: bound.document, result: null}];
  await assert.rejects(f.run(scroll, "dispatch", bound));
});

const chart = {action: "chart", label: "Sales"};

function chunk(type, data = Buffer.alloc(0)) {
  const result = Buffer.alloc(data.length + 12);
  result.writeUInt32BE(data.length);
  result.write(type, 4);
  data.copy(result, 8);
  result.writeUInt32BE(crc32(result.subarray(4, -4)), result.length - 4);
  return result;
}

const rows = Buffer.alloc(40100, 255);
for (let i = 0; i < rows.length; i += 401) rows[i] = 0;
function png({width = 100, depth = 8, extra = [], stream = deflateSync(rows),
              tail = Buffer.alloc(0)} = {}) {
  const header = Buffer.alloc(13);
  header.writeUInt32BE(width);
  header.writeUInt32BE(100, 4);
  header.set([depth, 6], 8);
  return Buffer.concat([Buffer.from("89504e470d0a1a0a", "hex"), chunk("IHDR", header),
    ...extra, chunk("IDAT", stream.subarray(0, 2)), chunk("IDAT", stream.subarray(2)),
    chunk("IEND"), tail]);
}

const rendered = png().toString("base64");
const changed = png({stream: deflateSync(Buffer.from(rows).fill(0, 1, 4))}).toString("base64");

function chartFixture(t) {
  const f = fixture(t);
  const events = {};
  Object.assign(window, {scrollX: 0, scrollY: 0, screenX: 20, screenY: 20, outerWidth: 400,
    outerHeight: 500, devicePixelRatio: 2, visualViewport: {scale: 1, offsetLeft: 0, offsetTop: 0},
    addEventListener: (event, fn) => { events[event] = fn; },
    removeEventListener: event => { delete events[event]; }});
  f.doc.createElement = name => {
    assert.equal(name, "canvas");
    return {
      getContext: () => ({
        drawImage: image => assert.equal(image, f.nodes[0]),
        getImageData: () => ({data: new Uint8ClampedArray(40000).fill(f.doc.transparent ? 0 : 255)})
      }),
      toDataURL: () => {
        if (f.doc.tainted) throw new Error("tainted");
        return "data:image/png;base64," + (f.doc.pixels ?? rendered);
      }
    };
  };
  const plain = {
    opacity: "1", filter: "none", maskImage: "none", mixBlendMode: "normal",
    overflowX: "visible", overflowY: "visible", clip: "auto",
    transform: "none", rotate: "none", translate: "none", scale: "none", clipPath: "none",
    objectFit: "fill", content: "normal",
    paddingTop: "0px", paddingRight: "0px", paddingBottom: "0px", paddingLeft: "0px",
    borderTopWidth: "0px", borderRightWidth: "0px", borderBottomWidth: "0px", borderLeftWidth: "0px",
    borderTopLeftRadius: "0px", borderTopRightRadius: "0px",
    borderBottomLeftRadius: "0px", borderBottomRightRadius: "0px"
  };
  f.node.parentElement = {style: {...plain}};
  f.node.style = {...plain};
  window.getComputedStyle = el => el.style;
  globalThis.HTMLImageElement = f.Anchor;
  t.after(() => { delete globalThis.HTMLImageElement; });
  f.doc.getAnimations = () => [];
  const src = new URL("/sales.jpg", source).href;
  Object.assign(f.node, {localName: "img", alt: "Sales", src, currentSrc: src,
    crossOrigin: null, complete: true, naturalWidth: 100, naturalHeight: 100});
  return {...f, events};
}

test("chart selection requires a unique visible plain image", async t => {
  const f = chartFixture(t);
  for (const path of ["/chart.svg", "/chart.gif", "/chart.jpg?token=x", "https://other.example/chart.jpg"]) {
    f.node.src = f.node.currentSrc = new URL(path, source).href;
    await assert.rejects(f.run(chart, "prepare"));
  }
  f.node.src = f.node.currentSrc = new URL("/chart.jpg", source).href;
  await assert.rejects(f.run({...chart, label: "sales"}, "prepare"));
  await assert.rejects(f.run({...chart, action: "editable"}, "prepare"));
  f.node.checkVisibility = () => false;
  await assert.rejects(f.run(chart, "prepare"));
  f.node.checkVisibility = () => true;
  f.node.getBoundingClientRect = () => ({left: -1, top: 1, width: 20, height: 20});
  await assert.rejects(f.run(chart, "prepare"));
});

test("chart refuses unsafe or excessive rendering before review", async t => {
  const f = chartFixture(t);
  for (const [obj, key, value] of [
    [f.node, "naturalWidth", 4097], [f.node, "crossOrigin", "anonymous"],
    [f.node.style, "filter", "blur(5px)"], [f.node.style, "opacity", "0.8"],
    [f.doc, "tainted", true], [f.doc, "transparent", true]
  ]) {
    const previous = obj[key];
    obj[key] = value;
    await assert.rejects(f.run(chart, "prepare"), undefined, key);
    obj[key] = previous;
  }
  f.node.naturalWidth = f.node.naturalHeight = 1025;
  await assert.rejects(f.run(chart, "prepare"));
});

test("plain chart retains the exact viewport box through dispatch", async t => {
  const f = chartFixture(t);
  const bound = await f.run(chart, "prepare");
  const approved = await f.run(chart, "approve", bound);
  const result = await f.run(chart, "dispatch", approved);
  assert.deepEqual(result.chart, {id: bound.chart.id, x: 0, y: 0, width: 50, height: 50,
    viewportWidth: 200, viewportHeight: 300});
  assert.deepEqual(f.sent, []);
});

test("chart review requires a plain image box at preparation and approval", async t => {
  const f = chartFixture(t);
  const style = f.node.style;
  for (const [key, value] of Object.entries({
    objectFit: "contain", content: 'url("other.jpg")', paddingBottom: "1px",
    borderLeftWidth: "1px", borderTopRightRadius: "4px", transform: "matrix(-1, 0, 0, 1, 0, 0)",
    clipPath: "inset(5px)", rotate: undefined
  })) {
    const previous = style[key];
    style[key] = value;
    await assert.rejects(f.run(chart, "prepare"), /Unavailable document or target/, key);
    style[key] = previous;
  }
  const bound = await f.run(chart, "prepare");
  style.objectFit = "cover";
  await assert.rejects(f.run(chart, "approve", bound), /Unavailable document or target/);
});

test("chart review binds one image, geometry, frame and active tab", async t => {
  for (const [name, change] of Object.entries({
    padded: f => { f.node.style.paddingRight = "5px"; },
    clipped: f => { f.node.parentElement.style.clipPath = "inset(3px)"; },
    mirrored: f => { f.node.parentElement.style.scale = "-1 1"; },
    duplicate: f => f.nodes.push({alt: "Sales"}),
    ambiguous: f => f.nodes.push({alt: " Sales "}),
    replacement: f => { f.nodes[0] = Object.assign(new f.Anchor(), f.node); },
    resource: f => { f.node.src = f.node.currentSrc = new URL("/other.jpg", source).href; },
    missing: f => { f.node.complete = false; },
    pixels: f => { f.doc.pixels = changed; },
    tainted: f => { f.doc.tainted = true; },
    overlay: f => f.nodes.push(Object.assign(new f.Anchor(), {alt: "", style: f.node.style})),
    moved: f => { window.screenX++; },
    resized: f => { globalThis.innerWidth++; },
    bounds: f => { f.node.getBoundingClientRect = () => ({left: 3, top: 0, width: 20, height: 20}); },
    scroll: f => f.events.scroll(),
    hidden: f => f.events.visibilitychange(),
    document: f => f.replace(),
    window: f => { f.win.id++; },
    tab: f => { f.tab.id++; },
    stop: f => f.stop(),
    expired: f => f.expire()
  })) {
    await t.test(name, async sub => {
      const f = chartFixture(sub);
      const bound = await f.run(chart, "prepare");
      assert.deepEqual(await f.run(chart, "approve", bound), bound);
      assert.ok(!JSON.stringify(bound).includes("sales.jpg"));
      f.expire = () => sub.mock.timers.tick(90001);
      change(f);
      await assert.rejects(f.run(chart, "dispatch", bound));
      assert.deepEqual(f.sent, []);
    });
  }
});

for (const mode of ["chart", "chart-display", "chart-size", "chart-expire", "chart-revoke", "chart-stop-decode",
                    "chart-change", "chart-late-change", "read", "navigate", "stop", "changed", "disconnect", "switch", "focus", "detach", "replace", "remove"]) {
  test("popup handshake · " + mode, async t => {
    const isChart = mode.startsWith("chart");
    const f = isChart ? chartFixture(t) : fixture(t);
    const fields = {code: {value: "ABCDEFGH2345"}, approve: {hidden: true}};
    f.doc.getElementById = id => fields[id] ??= {};
    fields.preview = {hidden: true, naturalWidth: 100, naturalHeight: 100,
      async decode() { this.currentSrc = this.src; }, removeAttribute(key) { delete this[key]; }};
    const messages = [];
    let deliver, disconnect, disconnected = false;
    const port = {
      onMessage: {addListener: cb => { deliver = cb; }},
      onDisconnect: {addListener: cb => { disconnect = cb; }},
      postMessage(message) { messages.push(message); },
      disconnect() { disconnected = true; }
    };
    const events = {};
    for (const name of ["onFocusChanged", "onActivated", "onDetached", "onRemoved", "onReplaced"]) {
      const owner = name === "onFocusChanged" ? f.api.windows : f.api.tabs;
      owner[name] = {addListener: cb => { events[name] = cb; }};
    }
    f.api.runtime = {connectNative(name) {
      assert.equal(name, "dev.canopy.tab");
      return port;
    }};
    f.api.tabs.get = async () => {
      f.tab.url = f.location.href = destination;
      f.replace();
      return f.tab;
    };
    globalThis.chrome = f.api;
    t.after(() => { delete globalThis.chrome; });
    async function flush(until = () => true) {
      for (let turn = 0; turn < 1000; turn++) {
        await new Promise(resolve => setImmediate(resolve));
        if (until()) return;
      }
      assert.fail("popup did not finish");
    }
    await import("../extension/popup.mjs?" + mode);
    fields.pair.onsubmit({preventDefault() {}});
    await flush();
    assert.deepEqual(messages[0], {phase: "pair", code: "ABCDEFGH2345", binding: {window: 3, tab: 7, url: source}});
    deliver({phase: "inspect", request: isChart ? chart : mode === "read" ? read : follow});
    await flush(() => messages.length === 2);
    assert.equal(messages[1].phase, "prepare");
    assert.equal(fields.approve.hidden, true);
    if (mode === "chart-stop-decode") fields.preview.decode = async () => fields.stop.onclick();
    deliver({phase: "review", ticket: "unique"});
    await flush(() => disconnected || !fields.approve.hidden);
    if (mode === "chart-stop-decode") {
      assert.ok(disconnected && fields.approve.hidden && fields.preview.hidden);
      assert.equal(fields.preview.src, undefined);
      assert.equal(messages.length, 2);
      return;
    }
    assert.equal(fields.approve.hidden, false);
    assert.match(fields.review.textContent, /Window 3 · Tab 7/);
    assert.ok(fields.review.textContent.includes(source));
    if (isChart) {
      assert.match(fields.review.textContent, /Sales\n50 × 50 CSS px/);
      assert.equal(fields.preview.hidden, false);
      assert.equal(fields.preview.src, "data:image/png;base64," + rendered);
      assert.match(fields.status.textContent, /rendered/i);
    } else if (mode !== "read") assert.ok(fields.review.textContent.includes(destination));
    assert.deepEqual(f.sent, []);
    if (mode === "chart-display") fields.preview.currentSrc = "data:image/png;base64," + changed;
    if (mode === "chart-size") fields.preview.naturalWidth++;
    if (mode === "chart-expire") t.mock.timers.tick(90001);
    if (mode === "chart-revoke") disconnect();
    if (mode === "chart-change") f.doc.pixels = changed;
    fields.approve.onclick();
    if (isChart) fields.approve.onclick();
    await flush(() => disconnected || messages.length === 3);
    if (["chart-display", "chart-size", "chart-change", "chart-expire", "chart-revoke"].includes(mode)) {
      assert.ok(disconnected && fields.preview.hidden);
      assert.equal(fields.preview.src, undefined);
      assert.equal(messages.length, 2);
      return;
    }
    if (mode === "chart-late-change") f.doc.pixels = changed;
    assert.deepEqual(messages[2], {phase: "approve", binding: messages[1].binding, ticket: "unique"});
    events.onRemoved(15); // Unrelated tab.
    if (mode === "switch") {
      events.onActivated({windowId: 3, tabId: 9});
      events.onActivated({windowId: 3, tabId: 7});
    }
    if (mode === "focus") {
      events.onFocusChanged(8);
      events.onFocusChanged(3);
    }
    if (mode === "detach") events.onDetached(7);
    if (mode === "remove") events.onRemoved(7);
    if (mode === "replace") events.onReplaced(12, 7);
    if (mode === "stop") fields.stop.onclick();
    if (mode === "disconnect") disconnect();
    if (mode === "changed") f.node.href += "x";
    deliver({phase: "dispatch"});
    await flush(() => disconnected || messages.length === 4);
    if (mode === "navigate" || mode === "read" || mode === "chart") {
      assert.equal(messages[3].phase, "result");
      if (mode === "chart") {
        const binding = messages[1].binding;
        assert.deepEqual(Object.keys(binding).sort(), ["chart", "destination", "document", "tab", "url", "window"]);
        assert.deepEqual(Object.keys(binding.chart).sort(),
          ["height", "id", "viewportHeight", "viewportWidth", "width", "x", "y"]);
        assert.deepEqual(messages[3], {phase: "result", binding, excerpt: null});
        assert.equal(messages[3].excerpt, null);
        assert.deepEqual(f.sent, []);
      } else if (mode === "navigate") {
        assert.deepEqual(f.sent, [destination]);
        assert.equal(messages[3].binding.url, destination);
      } else assert.equal(messages[3].excerpt, "Maps");
      deliver({phase: "done"});
      await flush();
    } else {
      assert.equal(messages.length, 3);
      assert.deepEqual(f.sent, []);
    }
    assert.ok(disconnected);
    assert.equal(fields.preview.src, undefined);
    assert.ok(!JSON.stringify(messages).includes("data:image"));
    assert.equal(fields.review.textContent, "");
  });
}

test("chart refuses a PNG prefix without a PNG before review", async t => {
  const f = chartFixture(t);
  f.doc.pixels = "AAAA";
  await assert.rejects(f.run(chart, "prepare"));
});

test("chart validates bounded canvas PNG before accepting a frozen source", async t => {
  const f = chartFixture(t);
  const corrupt = png();
  corrupt[30] ^= 1;
  const invalidFilter = Buffer.from(rows);
  invalidFilter[401] = 5;
  for (const [name, data] of Object.entries({
    crc: corrupt, truncated: png().subarray(0, -1), trailing: png({tail: Buffer.of(0)}),
    size: png({width: 101}), depth: png({depth: 16}),
    metadata: png({extra: [chunk("tEXt", Buffer.from("hidden"))]}),
    animated: png({extra: [chunk("acTL")]}),
    transparent: png({stream: deflateSync(Buffer.from(rows).fill(0, 4, 5))}),
    filter: png({stream: deflateSync(invalidFilter)}),
    short: png({stream: deflateSync(rows.subarray(1))}),
    expansion: png({stream: deflateSync(Buffer.alloc(2000000))}),
    incomplete: png({stream: deflateSync(rows).subarray(0, -1)}),
    second: png({stream: Buffer.concat([deflateSync(rows), deflateSync(rows)])})
  })) {
    f.doc.pixels = data.toString("base64");
    await assert.rejects(f.run(chart, "prepare"), undefined, name);
  }
  f.doc.pixels = rendered + "\n";
  await assert.rejects(f.run(chart, "prepare"));
  f.doc.pixels = png({extra: [chunk("sRGB", Buffer.of(0))]}).toString("base64");
  await f.run(chart, "prepare");
});

test("all canvas filters preserve opaque alpha across row boundaries", async t => {
  const f = chartFixture(t);
  for (const filter of [1, 2, 3, 4]) {
    const filtered = Buffer.alloc(rows.length);
    for (let y = 0; y < 100; y++) {
      const start = y * 401;
      filtered[start] = filter;
      filtered.fill([0, 255, y ? 0 : 255, y ? 128 : 255, y ? 0 : 255][filter], start + 1, start + 5);
      filtered.fill([0, 0, y ? 0 : 255, y ? 0 : 128, 0][filter], start + 5, start + 401);
    }
    const preview = new ChartPreview();
    f.doc.pixels = png({stream: deflateSync(filtered)}).toString("base64");
    await probe(f.api, chart, {window: 3, tab: 7, url: source}, "prepare", "key", () => true, undefined, preview);
    assert.equal(preview.source, "data:image/png;base64," + f.doc.pixels);
  }
});

test("revocation during PNG validation cannot restore a cleared preview", async () => {
  const preview = new ChartPreview();
  let live = true;
  const pending = preview.check("prepare", {
    preview: "data:image/png;base64," + rendered, intrinsic: {width: 100, height: 100}
  }, () => live);
  live = false;
  preview.clear();
  await assert.rejects(pending);
  assert.equal(preview.source, undefined);
});

test("chart rejects unexpected or non-numeric metadata before native review", async t => {
  const f = chartFixture(t);
  const execute = f.api.scripting.executeScript;
  for (const fields of [{preview: rendered}, {width: rendered}, {id: rendered}, {x: NaN}]) {
    f.api.scripting.executeScript = async args => {
      const frames = await execute(args);
      Object.assign(frames[0].result.chart, fields);
      return frames;
    };
    await assert.rejects(f.run(chart, "prepare"));
  }
});
