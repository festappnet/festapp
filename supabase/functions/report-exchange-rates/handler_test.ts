import {assertEquals} from "jsr:@std/assert@1";
import {createRateHandler} from "./handler.ts";
const day = "2026-10-02";
const request = () => new Request("https://example.invalid", {method: "POST", headers: {Authorization: "Bearer test"}});
Deno.test("rates require a verified user before external access", async () => {
  let calls = 0;
  const handler = createRateHandler({authorize: () => Promise.resolve(false), fetch: () => {calls++; throw Error();}});
  assertEquals((await handler(request())).status, 401);
  assertEquals(calls, 0);
  assertEquals((await handler(new Request("https://example.invalid", {method:"OPTIONS"}))).status,200);
});
Deno.test("CNB rates preserve quantity and date, cache and reject stale snapshots", async () => {
  let calls = 0;
  let time = Date.parse("2026-10-03");
  const handler = createRateHandler({authorize: () => Promise.resolve(true), now: () => time,
    fetch: () => {calls++; return Promise.resolve(new Response(JSON.stringify({rates:[{validFor:day,currencyCode:"JPY",amount:100,rate:14.123}]})));}});
  const result = await (await handler(request())).json();
  assertEquals(result.rates.JPY, {amount:"100",rate:"14.123"});
  assertEquals(result.date,day);
  await handler(request()); assertEquals(calls,1);
  time += 8*86400000;
  assertEquals((await handler(request())).status,503);
});

Deno.test("dated Sunday falls back to the official TXT and records Friday validity", async () => {
  const calls: string[] = [];
  let stored: unknown;
  const handler = createRateHandler({
    authorize: () => Promise.resolve(true),
    now: () => Date.parse("2026-10-04T20:00:00Z"),
    claimDate: () => Promise.resolve("fetch"),
    storeDate: (requested, fixing) => {
      stored = {requested, ...fixing};
      return Promise.resolve();
    },
    fetch: input => {
      calls.push(String(input));
      if (calls.length === 1) return Promise.reject(new Error("timeout"));
      return Promise.resolve(new Response("02.10.2026 #190\nzemě|měna|množství|kód|kurz\nEMU|euro|1|EUR|25,000\n"));
    },
  });
  const result = await handler(new Request("https://example.invalid?date=2026-10-04", {
    method: "POST", headers: {Authorization: "Bearer test"},
  }));
  assertEquals(result.status, 200);
  assertEquals(calls.length, 2);
  assertEquals(calls[0].endsWith("daily?date=2026-10-04"), true);
  assertEquals(calls[1].endsWith("denni_kurz.txt?date=04.10.2026"), true);
  assertEquals(stored, {requested: "2026-10-04", date: "2026-10-02", source: "CNB_TXT", units: 1, rate: "25.000"});
});

Deno.test("unpublished today uses the preceding official fixing and leaves the exact cache separate", async () => {
  let attempts = 0;
  let stored: unknown;
  let cached = false;
  const handler = createRateHandler({
    authorize: () => Promise.resolve(true),
    now: () => Date.parse("2026-10-05T07:00:00Z"),
    claimDate: () => Promise.resolve(cached ? "cached" : "fetch"),
    storeDate: (requested, fixing) => {
      stored = {requested, ...fixing};
      return Promise.resolve();
    },
    fetch: input => {
      attempts++;
      return Promise.resolve(String(input).includes("api.cnb.cz")
        ? Response.json({rates: [{validFor: "2026-10-02", currencyCode: "EUR", amount: 1, rate: 25}]})
        : new Response("02.10.2026 #190\nzemě|měna|množství|kód|kurz\nEMU|euro|1|EUR|25,000\n"));
    },
  });
  const req = new Request("https://example.invalid?date=2026-10-05", {method:"POST", headers:{Authorization:"Bearer test"}});
  const previous = await handler(req);
  assertEquals(previous.status, 200);
  assertEquals(await previous.json(), {state: "previous", date: "2026-10-05"});
  assertEquals(stored, {
    requested: "2026-10-05", date: "2026-10-02", source: "CNB_API",
    units: 1, rate: "25", publicationPending: true,
  });
  assertEquals(attempts, 2);
  cached = true;
  assertEquals((await handler(req)).status, 200);
  assertEquals(attempts, 2);
});


Deno.test("a stale dated response never substitutes for today's immediately preceding fixing", async () => {
  const handler = createRateHandler({
    authorize: () => Promise.resolve(true),
    now: () => Date.parse("2026-10-06T07:00:00Z"),
    claimDate: () => Promise.resolve("fetch"),
    storeDate: () => { throw new Error("Unexpected cache write"); },
    fetch: input => Promise.resolve(String(input).includes("api.cnb.cz")
      ? Response.json({rates: [{validFor: "2026-10-02", currencyCode: "EUR", amount: 1, rate: 25}]})
      : new Response("02.10.2026 #190\nzemě|měna|množství|kód|kurz\nEMU|euro|1|EUR|25,000\n")),
  });
  for (const date of ["2026-10-05", "2026-10-06"]) {
    const response = await handler(new Request(`https://example.invalid?date=${date}`, {
      method: "POST", headers: {Authorization: "Bearer test"},
    }));
    assertEquals(response.status, 503);
  }
});
