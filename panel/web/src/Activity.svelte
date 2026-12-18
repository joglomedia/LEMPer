<script>
  import { onMount, tick } from "svelte";
  import { submit, follow } from "./api.js";

  const labels = {
    accepted: "Confirmation accepted by the panel",
    checking: "Bash is checking the current review and permissions",
    applying: "Applying the reviewed service change",
    verifying: "Verifying service state",
    publishing: "Refreshing inventory",
    queued: "Package worker queued",
    running: "Bash package transaction running",
    preparing: "Preparing the reviewed package transaction",
    transaction: "Applying the package changes",
    checkingPackage: "Checking the installed state",
    succeeded: "Package transaction completed",
    rejected: "Review rejected. Open a new review.",
    interrupted: "Worker interrupted. Verify the host before acknowledging this request.",
    unconfirmed: "Outcome unconfirmed. Verify the host before acknowledging this request.",
    reverted: "Previous configuration restored. Check Nginx before reviewing again."
  };
  let events = $state([]);
  let message = $state("");
  let receipt = $state("");
  let requestID = $state("");
  let review = $state("");
  let pending = $state(false);
  let started = $state(0);
  let elapsed = $state(null);
  let checked = $state("");
  let activity;
  function add(phase) {
    const text = labels[phase] ?? "Service " + phase;
    if (events.at(-1)?.text !== text) events.push({text, time: new Date().toLocaleTimeString()});
  }

  onMount(() => {
    if (!globalThis.TextDecoderStream || !ReadableStream.prototype[Symbol.asyncIterator] ||
        !AbortSignal.any || !AbortSignal.timeout) return;
    const form = document.querySelector('main.services input[name="request_id"]')?.form;
    const existing = document.querySelector("[data-receipt]");
    review = location.pathname;
    let stop;
    const clock = setInterval(() => {
      if (pending && !receipt) elapsed = Math.floor((Date.now() - started) / 1000);
    }, 1000);
    function track(path, state, seconds) {
      elapsed = seconds ?? null;
      receipt = path;
      requestID = path.split("/").at(-1);
      add(state);
      if (!["queued","running"].includes(state)) { pending = false; return; }
      stop = follow("/api/v1" + path, result => {
        message = "";
        checked = new Date().toLocaleTimeString();
        elapsed = result.elapsed_seconds ?? null;
        if (result.state === "running" && result.phase) {
          add(({preparing:"preparing", applying:"transaction", verifying:"checkingPackage"})[result.phase]);
        } else add(result.state);
        pending = ["queued","running"].includes(result.state);
        return pending;
      }, denied => {
        if (denied) { location.replace(path); return; }
        message = "Receipt temporarily unavailable. Retrying the status check.";
      }, 1800, true);
    }
    if (existing) {
      if (!["queued", "running"].includes(existing.dataset.state)) return () => clearInterval(clock);
      existing.hidden = true;
      started = Date.now();
      pending = true;
      track(existing.dataset.receipt, existing.dataset.state);
    }
    async function confirm(event) {
      event.preventDefault();
      if (pending || events.length) return;
      started = Date.now();
      pending = true;
      requestID = form.elements.request_id.value;
      form.querySelector("button").disabled = true;
      try {
        const request = submit(form, add);
        form.reset();
        (form.closest("#nginx-review") ?? form).hidden = true;
        tick().then(() => activity?.focus());
        const response = await request;
        if (response.error) {
          message = response.error;
        } else if (response.receipt) {
          history.replaceState(null, "", response.receipt);
          track(response.receipt, response.result.state, response.result.elapsed_seconds);
          return;
        } else {
          add(response.result.state);
          add("health " + response.result.health);
          if (response.result.boot) add("boot state " + response.result.boot);
        }
      } catch (error) {
        message = error.message === "409" ? "Review expired. Check the current service state again." :
          error.message === "403" ? "Confirmation denied. Review again and use a fresh code." :
          "No confirmed response. Check the service or its receipt before retrying.";
      }
      pending = false;
    }
    form?.addEventListener("submit", confirm);
    return () => { clearInterval(clock); stop?.(); form?.removeEventListener("submit", confirm); };
  });
</script>

{#if started}
  <section class="card activity" aria-label="Operation progress" tabindex="-1" bind:this={activity}>
    <h2>{pending ? "In progress" : "Operation record"}{#if elapsed !== null} · {elapsed >= 60 ? Math.floor(elapsed / 60) + "m " : ""}{elapsed % 60}s{/if}</h2>
    {#if receipt && checked}<p>Last status check at {checked}. Times below show when updates arrived.</p>{/if}
    <ol role="log" aria-live="polite">
      {#each events as event}
        <li><time>{event.time}</time> {event.text}</li>
      {/each}
    </ol>
    {#if pending}<progress aria-label="Waiting for the next update"></progress>{/if}
    {#if message}<p class="error" role="alert">{message}</p>{/if}
    <p>Request <code>{requestID}</code></p>
    {#if receipt}<p><a href={receipt}>View receipt</a></p>{/if}
    <p><a href="/stack">Stack overview</a> {#if !pending && !receipt} · <a href={review}>Review again</a>{/if}</p>
  </section>
{/if}

<style>
  .activity {margin-block:1rem}
  ol {padding:1rem;list-style:none;background:#10291e;color:#f2fff7;border-radius:.65rem;font: .88rem/1.8 "Source Code Pro",monospace;overflow-wrap:anywhere}
  time {color:#a8e2b3;margin-right:.6rem}
  progress {width:100%;accent-color:var(--green)}
</style>
