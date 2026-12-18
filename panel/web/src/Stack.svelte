<script>
  import { onMount } from "svelte";
  import { follow } from "./api.js";

  let snapshot = $state(null);
  let stale = $state(false);
  let query = $state("");
  let filter = $state("all");
  const matches = (row) => {
    const names = [row.name, ...row.units.map(unit => unit.name)];
    return names.some(n => n.includes(query.trim().toLowerCase())) &&
      (filter === "all" || row.installation === filter || row.units.some(u => u.state === filter));
  };
  let rows = $derived(snapshot?.rows.filter(matches) ?? []);
  onMount(() => {
    if (!AbortSignal.any || !AbortSignal.timeout) return;
    const fallback = document.querySelector('[aria-labelledby="components"]');
    return follow("/api/v1/stack", data => {
      if (!data.rows?.length) {
        if (snapshot) location.replace("/stack");
        return;
      }
      fallback.hidden = true;
      snapshot = data;
      stale = false;
    }, denied => {
      if (denied) location.replace("/stack");
      stale = true;
    });
  });
</script>

{#if stale}<p class="error" role="alert">Updates interrupted. Showing the last reading while reconnecting.</p>{/if}
{#if snapshot}
  <section class="card stack-catalog" aria-labelledby="live-heading">
    <h2 id="live-heading">Services and components</h2>
    <p>{snapshot.checked ? "Service check " + snapshot.checked : "Service check unavailable"} · Inventory {snapshot.observed}</p>
    <div class="tools">
      <input type="search" aria-label="Filter services" placeholder="Find a component or instance" bind:value={query}>
      <select aria-label="Filter by state" bind:value={filter}>
        <option value="all">All states</option>
        {#each ["active","starting","stopping","stopped","failed","unknown","installed","absent"] as state}
          <option value={state}>{state[0].toUpperCase()+state.slice(1)}</option>
        {/each}
      </select>
      <small>{rows.length} of {snapshot.rows.length}</small>
    </div>
    {#each rows as row (row.name)}
      <article>
        <div>
          <h3>{row.name}</h3>
          <span class="status-badge" data-state={row.installation}>{row.installation}</span>
          {#if row.ownership === "managed"}<small>LEMPer marker present</small>{/if}
        </div>
        <div>
          {#each row.units as unit (unit.name)}
            <div class="unit"><bdi>{unit.name}</bdi><span class="status-badge" data-state={unit.state}>{unit.state}</span></div>
          {:else}<small>No reported instance</small>{/each}
        </div>
        <div class="actions">
          {#each row.actions as action (action.url)}
            <a href={action.url} aria-label={action.label + " · " + row.name}>{action.label}</a>
          {/each}
        </div>
      </article>
    {:else}<p>No components match these filters.</p>{/each}
  </section>
{/if}

<style>
  .tools,.unit,.actions {display:flex;flex-wrap:wrap;align-items:center;gap:.5rem}
  .tools {margin:1rem 0}
  .tools input {flex:1;min-width:min(15rem,100%);margin:0}
  .tools select {width:auto;margin:0}
  article {display:grid;grid-template-columns: minmax(0,1fr) minmax(0,1.4fr) minmax(0,1.5fr);gap:1rem;padding:1rem 0;border-top:1px solid var(--divider);align-items:center}
  .unit {overflow-wrap:anywhere;margin:.25rem 0}
  .status-badge {text-transform:capitalize}
  article small {display:block;margin-top:.25rem}
  .actions a {padding:.35rem .6rem;background:var(--well);border-radius:.4rem;text-decoration:none;font-size:.87rem;font-weight:600}
  .actions a:hover {background:var(--selected)}
  @media(max-width:780px){article{grid-template-columns:1fr;gap:.45rem}}
</style>
