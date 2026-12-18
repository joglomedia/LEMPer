// Schedule after each response. Never overlap slow probes or repeat a POST.
export function follow(url, receive, interrupted, delay = 2500, background = false) {
  let timer, stopped = false, busy = false;
  const lifetime = new AbortController();
  async function refresh() {
    clearTimeout(timer);
    if (busy || stopped || (!background && document.hidden)) return;
    busy = true;
    try {
      const response = await fetch(url, {
        cache: "no-store", headers: { Accept: "application/json" },
        signal: AbortSignal.any([lifetime.signal, AbortSignal.timeout(12000)])
      });
      if (response.redirected || [401, 403, 404].includes(response.status)) {
        stopped = true;
        interrupted(true);
        return;
      }
      if (!response.ok) throw new Error();
      const data = await response.json();
      if (!lifetime.signal.aborted) stopped = receive(data) === false;
    } catch {
      if (!lifetime.signal.aborted) interrupted(false);
    } finally {
      busy = false;
      if (!stopped && (background || !document.hidden)) timer = setTimeout(refresh, delay);
    }
  }
  document.addEventListener("visibilitychange", refresh, {signal: lifetime.signal});
  if (background) window.addEventListener("focus", refresh, {signal: lifetime.signal});
  window.addEventListener("pageshow", e => { if (e.persisted) refresh(); }, {signal: lifetime.signal});
  refresh();
  return () => { stopped = true; clearTimeout(timer); lifetime.abort(); };
}

export async function submit(form, receive) {
  const response = await fetch(form.action, {
    method: "POST", body: new URLSearchParams(new FormData(form)),
    headers: { Accept: "application/x-ndjson" }, redirect: "error"
  });
  if (!response.ok || response.headers.get("content-type") !== "application/x-ndjson")
    throw new Error(String(response.status));
  let buffer = "";
  for await (const chunk of response.body.pipeThrough(new TextDecoderStream())) {
    buffer += chunk;
    if (buffer.length > 16384) throw new Error();
    const lines = buffer.split("\n");
    buffer = lines.pop();
    for (const line of lines) {
      const event = JSON.parse(line);
      if (event.result || event.error) return event;
      receive(event.phase);
    }
  }
  throw new Error();
}
