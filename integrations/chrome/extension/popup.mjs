import {active, probe, ChartPreview} from "./tab.mjs";

const get = id => document.getElementById(id);
let port, reply, approved, timer;
let open = true;
const live = () => open;
const preview = new ChartPreview();
const key = crypto.randomUUID();
// Point-in-time checks alone miss switching away and back during review.
// These listeners live only in the toolbar popup. No background monitoring.
const invoked = active(chrome).then(initial => {
  const revoke = () => finish("Tab or window changed. Check Chrome and start a new review.");
  chrome.windows.onFocusChanged.addListener(id => {
    if (id !== initial.window) revoke();
  });
  chrome.tabs.onActivated.addListener(({windowId, tabId}) => {
    if (windowId === initial.window && tabId !== initial.tab) revoke();
  });
  const lost = id => { if (id === initial.tab) revoke(); };
  chrome.tabs.onDetached.addListener(lost);
  chrome.tabs.onRemoved.addListener(lost);
  chrome.tabs.onReplaced.addListener((_, previous) => lost(previous));
  return initial;
}).catch(() => null);

function finish(status) {
  if (!open) return;
  open = false;
  clearTimeout(timer);
  approved = null;
  preview.clear();
  get("preview").hidden = true;
  get("preview").removeAttribute("src");
  get("code").value = "";
  get("pair").hidden = get("approve").hidden = get("stop").hidden = true;
  get("review").textContent = "";
  get("status").textContent = status;
  port?.disconnect();
}

function exchange(message, expected) {
  return new Promise((resolve, reject) => {
    if (!open || reply) return reject();
    reply = response => response.phase === expected ? resolve(response) : reject();
    port.postMessage(message);
  });
}

async function run() {
  const original = await invoked;
  if (!original) throw new Error();
  const initial = await active(chrome, original);
  if (!open) return;
  port = chrome.runtime.connectNative("dev.canopy.tab");
  port.onDisconnect.addListener(() => finish("Disconnected. Check Chrome and Canopy before trying again."));
  port.onMessage.addListener(message => {
    const handler = reply;
    reply = null;
    if (handler) handler(message);
    else finish("Unexpected reply. Stopped.");
  });
  const {request} = await exchange({phase: "pair", binding: initial, code: get("code").value}, "inspect");
  get("code").value = "";
  const binding = await probe(chrome, request, initial, "prepare", key, live, undefined, preview);
  const review = await exchange({phase: "prepare", binding}, "review");
  if (!open) return;
  const summary = {chart: "Identify static chart only", read: "Read a visible excerpt", scroll: "Scroll to heading", follow: "Navigate via link"};
  get("review").textContent = [
    "Window " + binding.window + " · Tab " + binding.tab,
    binding.url, summary[request.action], request.label, binding.destination,
    binding.chart && `${binding.chart.width} × ${binding.chart.height} CSS px at (${binding.chart.x}, ${binding.chart.y})`
  ].filter(Boolean).join("\n");
  get("status").textContent = "Check this exact tab and action. Sites can react to scrolling or redirect navigation.";
  if (binding.chart) {
    const image = get("preview");
    image.src = preview.source;
    await image.decode();
    if (!open) return;
    await preview.verifyDecoded(image);
    if (!open) return;
    image.hidden = false;
    get("status").textContent = "Review these frozen rendered pixels. The original JPEG bytes are unavailable. No image will be sent.";
    get("approve").textContent = "Confirm chart once";
  }
  get("approve").hidden = false;
  await new Promise(resolve => { approved = resolve; });
  if (binding.chart) preview.verifyDisplay(get("preview"));
  const fresh = await probe(chrome, request, binding, "approve", key, live, undefined, preview);
  const deadline = Date.now() + 1500;
  await exchange({phase: "approve", binding: fresh, ticket: review.ticket}, "dispatch");
  const checked = await probe(chrome, request, binding, "dispatch", key, live, deadline, preview);
  const excerpt = binding.chart ? null : checked;
  let result = binding.chart ? checked : binding;
  if (binding.destination) {
    // Wait for the specific tab to finish. Never repeat navigation.
    const end = Date.now() + 8000;
    while (true) {
      if (!open || Date.now() >= end) throw new Error();
      const tab = await chrome.tabs.get(binding.tab);
      if (tab.status === "complete" && tab.url === binding.destination) break;
      await new Promise(resolve => setTimeout(resolve, 100));
    }
    result = await probe(chrome, request, {...initial, url: binding.destination}, "landed", key, live);
    if (result.document === binding.document) throw new Error();
  }
  await exchange({phase: "result", binding: result, excerpt}, "done");
  finish("Checked. Return to Canopy to see the result.");
}

get("pair").onsubmit = event => {
  event.preventDefault();
  get("pair").hidden = true;
  get("status").textContent = "Checking this tab…";
  timer = setTimeout(() => finish("Expired. Check the tab before retrying."), 90000);
  run().catch(() => finish("Unavailable, unsafe or changed. Check the tab before retrying."));
};
get("approve").onclick = () => {
  get("approve").hidden = true;
  approved?.();
};
get("stop").onclick = () => finish("Stopped. Check the tab for any action already sent.");
