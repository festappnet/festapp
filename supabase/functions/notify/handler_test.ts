import { assertEquals, assertExists } from "jsr:@std/assert@1";

type Handler = (request: Request) => Promise<Response>;
const notification = "a0000000-0000-4000-8000-000000000001";
const secret = "fixture-notification-webhook-token";
let handler: Handler;
async function fixture(run: (handle: Handler, calls: Record<string, unknown>[]) => Promise<void>, rejection?: "quota" | "dispatch") {
  const names = { SUPABASE_URL: "https://push-test.invalid", SUPABASE_SERVICE_ROLE_KEY: "fixture-key", NOTIFY_WEBHOOK_TOKEN: secret };
  const before = Object.fromEntries(Object.keys(names).map(k => [k, Deno.env.get(k)]));
  const originalFetch = globalThis.fetch;
  const originalServe = Deno.serve;
  const calls: Record<string, unknown>[] = [];
  try {
    for (const [k,v] of Object.entries(names)) Deno.env.set(k,v);
    if (!handler) {
      Deno.serve = ((fn: Handler) => { handler=fn; return {} as Deno.HttpServer; }) as typeof Deno.serve;
      await import("./index.ts?push-behavior");
    }
    const { supabaseAdmin } = await import("../_shared/supabaseUtil.ts");
    Object.defineProperty(supabaseAdmin,"rpc",{configurable:true,value: async (name: string, args: unknown) => {
      if (name === "admit_notification_delivery_v1") {
        assertEquals(args,{p_notification:notification});
        if (rejection==="quota") return {data:null,error:{code:"PT429"}};
        if (rejection==="dispatch") return {data:{allowed:false},error:null};
        return {data:{id:notification,allowed:true,organization:1,occasion:2,occasion_link:"canonical-event",to:["canonical-user"],heading:"Canonical heading",content:"Canonical message",data:{path:"news"}},error:null};
      }
      assertEquals(name,"get_organization_notification_delivery_config");
      return {data:{onesignal_app_id:"fixture-app",onesignal_rest_api_key:"fixture-provider-key",default_url:"https://app.example.invalid"},error:null};
    }});
    globalThis.fetch = async (input, init) => {
      assertEquals(String(input),"https://onesignal.com/api/v1/notifications");
      assertExists(init?.signal);
      calls.push(JSON.parse(String(init?.body)));
      return Response.json({id:"fixture-provider-receipt"});
    };
    await run(handler,calls);
  } finally {
    globalThis.fetch=originalFetch;Deno.serve=originalServe;
    for (const [k,v] of Object.entries(before)) { if(v===undefined)Deno.env.delete(k);else Deno.env.set(k,v); }
  }
}
const request = (token=secret) => new Request("https://push-test.invalid/notify",{method:"POST",headers:{Authorization:`Bearer ${token}`,"Content-Type":"application/json"},body:JSON.stringify({record:{id:notification,organization:999,content:"forged content",to:["foreign-user"]}})});

Deno.test("signed push loads canonical content and reuses the existing log UUID for provider replay",async()=>{
  await fixture(async(handle,calls)=>{
    assertEquals((await handle(request())).status,202);
    assertEquals((await handle(request())).status,202);
    assertEquals(calls.length,2);
    for (const payload of calls) {
      assertEquals(payload.idempotency_key,notification);
      assertEquals(payload.contents,{en:"Canonical message"});
      assertEquals(payload.data, {
        kind: "occasion_navigation",
        occasion: "canonical-event",
        path: "news",
      });
      assertEquals(payload.include_aliases,{external_id:["canonical-user"]});
    }
  });
});
for (const rejection of ["quota","dispatch"] as const) Deno.test(`${rejection} rejection never calls the push provider`,async()=>{
  await fixture(async(handle,calls)=>{assertEquals((await handle(request())).status,429);assertEquals(calls.length,0);},rejection);
});
Deno.test("unsigned push never reaches provider work",async()=>{
  await fixture(async(handle,calls)=>{assertEquals((await handle(request("wrong"))).status,401);assertEquals(calls.length,0);});
});

Deno.test("webmail delivery uses the native app credential and never falls back to the event app", async () => {
  await fixture(async (handle) => {
    const { supabaseAdmin } = await import("../_shared/supabaseUtil.ts");
    const account = "51000000-0000-4000-8000-000000000001";
    const app = "native-fixture-app";
    const subscription = "51000000-0000-4000-8000-000000000002";
    const calls: string[] = [];
    let configured = false;
    Object.defineProperty(supabaseAdmin, "rpc", { configurable: true, value: (name: string, args: unknown) => {
      if (name === "admit_notification_delivery_v1") {
        return { data: {
          id: notification, allowed: true, organization: 8, to: account, mobile_android: true,
          can_reply: true,
          data: { kind: "webmail_incoming", mailbox: account, message: notification },
        }, error: null };
      }
      assertEquals(name, "get_webmail_push_delivery_config");
      assertEquals(args, { p_organization_id: 8 });
      return { data: configured ? {
        app_id: app, api_key: "native-fixture-key",
        reply_min_app_version: "0.20.729", reply_label: "Odpovědět",
      } : null, error: null };
    } });
    globalThis.fetch = (input, init) => {
      const url = String(input);
      calls.push(url);
      assertEquals(new Headers(init?.headers).get("authorization"), "Key native-fixture-key");
      if (url.includes("/users/")) {
        assertEquals(url, `https://api.onesignal.com/apps/${app}/users/by/external_id/${account}`);
        return Promise.resolve(Response.json({ identity: { external_id: account }, subscriptions: [
          { id: subscription, app_id: app, type: "AndroidPush", enabled: true, app_version: "1339" },
        ] }));
      }
      assertEquals(url, "https://api.onesignal.com/notifications");
      const payload = JSON.parse(String(init?.body));
      assertEquals(payload.app_id, app);
      assertEquals(payload.include_subscription_ids, [subscription]);
      assertEquals(payload.buttons, [{ id: "webmail_reply", text: "Odpovědět" }]);
      return Promise.resolve(Response.json({ id: "fixture-provider-receipt" }));
    };
    assertEquals((await handle(request())).status, 503);
    assertEquals(calls, []);
    configured = true;
    assertEquals((await handle(request())).status, 202);
    assertEquals(calls.length, 2);
  });
});

Deno.test("webmail pushes contain a bounded preview and reach only supported native subscriptions", async () => {
  const { buildWebmailPush } = await import("./webmailPush.ts");
  const user = "51000000-0000-4000-8000-000000000001";
  const subscription = "51000000-0000-4000-8000-000000000002";
  const mailbox = "51000000-0000-4000-8000-000000000003";
  const message = "51000000-0000-4000-8000-000000000004";
  const app = "fixture-app";
  const admitted = {
    id: notification, organization: 8, to: user,
    mobile_ios: true, mobile_android: false,
    data: { kind: "webmail_incoming", mailbox, message } as const,
    notification_subject: "Program\r\nVelehradu",
    notification_text: "První informace\n" + "ž".repeat(150),
    content: "private whole message",
  };
  const supported = { id: subscription, app_id: app, type: "iOSPush", enabled: true, app_version: "0.20.729" };
  const fetchUser: typeof fetch = (input, init) => {
    assertEquals(String(input), `https://api.onesignal.com/apps/${app}/users/by/external_id/${user}`);
    assertEquals(new Headers(init?.headers).get("authorization"), "Key fixture-secret");
    return Promise.resolve(Response.json({
      identity: { external_id: user },
      subscriptions: [
        supported, supported,
        { ...supported, id: "51000000-0000-4000-8000-000000000005", app_version: "0.20.728" },
        { ...supported, id: "51000000-0000-4000-8000-000000000006", type: "Android" },
        { ...supported, id: "51000000-0000-4000-8000-000000000007", app_id: "foreign-app" },
        { ...supported, id: "51000000-0000-4000-8000-000000000008", enabled: false },
      ],
    }));
  };
  const payload = await buildWebmailPush(admitted, app, "fixture-secret", fetchUser);
  assertExists(payload);
  assertEquals(payload.include_subscription_ids, [subscription]);
  assertEquals(payload.data, { ...admitted.data, organization: 8, recipient: user });
  assertEquals(payload.idempotency_key, notification);
  assertEquals(payload.thread_id, `webmail:${mailbox}`);
  assertEquals(payload.android_group, payload.thread_id);
  assertEquals("collapse_id" in payload, false);
  assertEquals(payload.headings, { en: "Program Velehradu", cs: "Program Velehradu" });
  assertEquals(payload.contents.cs.length, 120);
  assertEquals(payload.contents.cs.startsWith("První informace "), true);
  assertEquals(payload.contents.cs.endsWith("…"), true);
  assertEquals(JSON.stringify(payload).includes("private whole message"), false);
  const htmlOnly = await buildWebmailPush({
    ...admitted,
    notification_text: "",
    notification_html: "<head><style>.secret{}</style></head><body><p>Začínáme &amp; vítáme vás.</p><script>hidden</script><div>Přijďte včas.</div></body>",
  }, app, "fixture-secret", fetchUser);
  assertEquals(htmlOnly?.contents.cs, "Začínáme & vítáme vás. Přijďte včas.");
  const policy = { minimumVersion: "0.20.730", label: "Odpovědět" };
  const supportedReply = { ...supported, app_version: "0.20.730" };
  const deliverTo = (...subscriptions: typeof supported[]): typeof fetch => () =>
    Promise.resolve(Response.json({ identity: { external_id: user }, subscriptions }));
  const rich = {
    ...admitted, extended_preview: true, can_reply: true,
    notification_text: "", notification_html: "<p>" + "ž".repeat(420) + "</p>",
  };
  const reply = await buildWebmailPush(rich, app, "fixture-secret", deliverTo(supportedReply), policy);
  assertEquals(reply?.contents.cs, "ž".repeat(359) + "…");
  assertEquals(reply?.buttons, [{ id: "webmail_reply", text: "Odpovědět" }]);
  assertEquals((await buildWebmailPush(
    { ...rich, can_reply: false }, app, "fixture-secret", deliverTo(supportedReply), policy,
  ))?.buttons, undefined);
  const old = { ...supported, id: "51000000-0000-4000-8000-000000000009" };
  const mixed = await buildWebmailPush(rich, app, "fixture-secret", deliverTo(old, supportedReply), policy);
  assertEquals(mixed?.include_subscription_ids, [old.id, supportedReply.id]);
  assertEquals(mixed?.buttons, undefined);
  assertEquals(mixed?.idempotency_key, notification);
  assertEquals(await buildWebmailPush(
    { ...admitted, mobile_ios: false }, app, "fixture-secret", fetchUser,
  ), null);
});

Deno.test("webmail shows the actual sender, topic and newest readable lines without forwarding metadata", async () => {
  const { buildWebmailPush } = await import("./webmailPush.ts");
  const user = "51000000-0000-4000-8000-000000000001";
  const admitted = {
    id: notification, organization: 8, to: user, mobile_ios: true, mobile_android: false,
    data: { kind: "webmail_incoming", mailbox: "51000000-0000-4000-8000-000000000003", message: notification } as const,
    notification_sender: "Jana\r\nNová",
    notification_subject: "→ Fwd: RE: Příjezd",
  };
  const fetchUser: typeof fetch = () => Promise.resolve(Response.json({
    identity: { external_id: user },
    subscriptions: [{
      id: "51000000-0000-4000-8000-000000000002", app_id: "app", type: "iOSPush", enabled: true, app_version: "0.20.731",
    }],
  }));
  const forwarded = await buildWebmailPush({
    ...admitted,
    notification_text: [
      "---------- Forwarded mail ---------", "> From: Karel <karel@example.org>",
      "> Date: Mon, 7 Dec 2026 10:00", "> Subject: Příjezd", "> To: " + "team@example.org, ".repeat(35),
      "> > Přijedeme 14. ledna", "> v 16:00.", "> -- ", "> Karel",
    ].join("\r\n"),
  }, "app", "key", fetchUser);
  assertEquals(forwarded?.headings, { cs: "Jana Nová", en: "Jana Nová" });
  assertEquals(forwarded?.contents.cs, "Příjezd - Přijedeme 14. ledna v 16:00.");
  assertEquals(forwarded?.contents.en, forwarded?.contents.cs);
  const reply = await buildWebmailPush({
    ...admitted, notification_text: "Potvrzuji.\n\nDne 12. 12. 2026 Jana napsala:\n> Stará zpráva",
  }, "app", "key", fetchUser);
  assertEquals(reply?.contents.cs, "Příjezd - Potvrzuji.");
  const html = await buildWebmailPush({
    ...admitted, notification_subject: "Fwd: ↪️ ‐‐‐ Forwarded mail ‐‐‐",
    notification_html: "<blockquote><div>--- Přeposlaná zpráva ---</div>Od: Pavel<br>Datum: 12.12.<br>" +
      "Komu: tým<br>Předmět: Příjezd<br><p>Jedu vlakem &amp; autobusem.</p></blockquote>",
  }, "app", "key", fetchUser);
  assertEquals(html?.contents.cs, "Příjezd - Jedu vlakem & autobusem.");
  const headerOnly = await buildWebmailPush({
    ...admitted, notification_text: "Od: Pavel\nOdesláno: včera\nKomu: tým\nPředmět: Příjezd",
  }, "app", "key", fetchUser);
  assertEquals(headerOnly?.contents.cs, "Příjezd");
  const normal = await buildWebmailPush({
    ...admitted, notification_text: "Příjezd v 10:00\nDatum: 20. ledna\nCena: 200 Kč\n> Stará zpráva",
  }, "app", "key", fetchUser);
  assertEquals(normal?.contents.cs, "Příjezd v 10:00 Datum: 20. ledna Cena: 200 Kč");
  const entities = await buildWebmailPush({
    ...admitted,
    notification_text: "P&#345;ijedeme v ned&#283;li&nbsp;&amp; p&#x159;ivezeme &#128578;. <tým> A&B ?x=1&copy=2 &amp;lt;",
    notification_html: "<p>Other alternative</p>",
  }, "app", "key", fetchUser);
  assertEquals(entities?.contents.cs, "Příjezd - Přijedeme v neděli & přivezeme 🙂. <tým> A&B ?x=1&copy=2 &lt;");
  assertEquals(entities?.contents.en, entities?.contents.cs);
  const accented = await buildWebmailPush({
    ...admitted, notification_subject: "", notification_text: "&#382;".repeat(130),
  }, "app", "key", fetchUser);
  assertEquals(accented?.contents.cs, "ž".repeat(119) + "…");
  const distinct = await buildWebmailPush({
    ...admitted, notification_subject: "Hi", notification_text: "High season starts tomorrow.",
  }, "app", "key", fetchUser);
  assertEquals(distinct?.contents.cs, "Hi - High season starts tomorrow.");
});

Deno.test("webmail uses the Android build code for push and reply eligibility", async () => {
  const { buildWebmailPush } = await import("./webmailPush.ts");
  const user = "51000000-0000-4000-8000-000000000001";
  const app = "fixture-app";
  const android = "51000000-0000-4000-8000-000000000002";
  const admitted = {
    id: notification, organization: 8, to: user,
    mobile_ios: false, mobile_android: true, can_reply: true,
    data: {
      kind: "webmail_incoming", mailbox: "51000000-0000-4000-8000-000000000003",
      message: "51000000-0000-4000-8000-000000000004",
    } as const,
  };
  const deliverTo = (appVersion: string): typeof fetch => () => Promise.resolve(Response.json({
    identity: { external_id: user },
    subscriptions: [{ id: android, app_id: app, enabled: true, type: "AndroidPush", app_version: appVersion }],
  }));
  const policy = { minimumVersion: "0.20.731", label: "Odpovědět" };
  assertEquals(await buildWebmailPush(admitted, app, "fixture-secret", deliverTo("1332"), policy), null);
  const basic = await buildWebmailPush(admitted, app, "fixture-secret", deliverTo("1333"), policy);
  assertEquals(basic?.include_subscription_ids, [android]);
  assertEquals(basic?.buttons, undefined);
  const reply = await buildWebmailPush(admitted, app, "fixture-secret", deliverTo("1339"), policy);
  assertEquals(reply?.include_subscription_ids, [android]);
  assertEquals(reply?.buttons, [{ id: "webmail_reply", text: "Odpovědět" }]);
  const unknownPolicy = await buildWebmailPush(admitted, app, "fixture-secret", deliverTo("1339"), {
    ...policy, minimumVersion: "0.21.0",
  });
  assertEquals(unknownPolicy?.include_subscription_ids, [android]);
  assertEquals(unknownPolicy?.buttons, undefined);
});
