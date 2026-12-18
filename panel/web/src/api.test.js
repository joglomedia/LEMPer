import { afterEach, expect, test } from "bun:test";
import { follow, submit } from "./api.js";

const originals = { fetch, FormData, document: globalThis.document, window: globalThis.window };
afterEach(() => Object.assign(globalThis, originals));

test("decode split phases and stop at the terminal receipt without resubmitting", async () => {
  const phases = [];
  let count = 0;
  globalThis.FormData = class extends URLSearchParams {};
  globalThis.fetch = async (_, init) => {
    count++;
    expect(init.method).toBe("POST");
    expect(init.redirect).toBe("error");
    return new Response(new ReadableStream({
      start(controller) {
        for (const part of ['{"phase":"apply', 'ing"}\n{"phase":"verifying"}\n', '{"result":{"state":"started"}}\n'])
          controller.enqueue(new TextEncoder().encode(part));
        controller.close();
      }
    }), {headers: {"content-type":"application/x-ndjson"}});
  };
  const event = await submit({action:"/services/dns/start"}, phase => phases.push(phase));
  expect(count).toBe(1);
  expect(phases).toEqual(["applying","verifying"]);
  expect(event.result.state).toBe("started");
});

test("an interrupted submission cannot be mistaken for success", async () => {
  globalThis.FormData = class extends URLSearchParams {};
  globalThis.fetch = async () => new Response('{"phase":"checking"}\n',
    {headers: {"content-type":"application/x-ndjson"}});
  await expect(submit({action:"/services/dns/start"}, () => {})).rejects.toThrow();
});

test("a hidden tab pauses job reads and a denied receipt stops polling", async () => {
  globalThis.document = new EventTarget();
  globalThis.window = new EventTarget();
  document.hidden = true;
  let calls = 0;
  globalThis.fetch = async () => { calls++; return new Response("",{status:403}); };
  let stop;
  const denied = new Promise(resolve => {
    stop = follow("/api/v1/services/restic/install/jobs/example", () => { throw new Error(); }, resolve);
  });
  expect(calls).toBe(0);
  document.hidden = false;
  document.dispatchEvent(new Event("visibilitychange"));
  expect(await denied).toBe(true);
  document.dispatchEvent(new Event("visibilitychange"));
  expect(calls).toBe(1);
  stop();
});

test("background receipt reads stop on interruption even when focus returns", async () => {
  globalThis.document = new EventTarget();
  globalThis.window = new EventTarget();
  document.hidden = true;
  let calls = 0;
  globalThis.fetch = async () => Response.json({state: ++calls === 1 ? "running" : "interrupted"});
  let stop;
  await new Promise((resolve, reject) => {
    stop = follow("/receipt", result => {
      if (result.state === "running") return true;
      resolve();
      return false;
    }, reject, 1, true);
  });
  window.dispatchEvent(new Event("focus"));
  stop();
  expect(calls).toBe(2);
});
