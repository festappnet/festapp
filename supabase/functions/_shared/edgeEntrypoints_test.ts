import { assertEquals, assertExists } from "jsr:@std/assert@1";
import { Buffer } from "node:buffer";
import { orderPaymentArtwork } from "../customer-order-access/paymentArtwork.ts";
import { presentPayment } from "./paymentPresentation.ts";
import { generateQrCode } from "./qrCodePayment.ts";

Deno.test("overview payment artwork authorizes the target order and matches the current payment email", async () => {
  const payment = {
    amount: 150,
    currency_code: "CZK",
    account_number: "CZ6508000000192000145399",
    variable_symbol: "123456789",
  };
  const token = "a".repeat(64);
  const input = {
    token,
    orderId: 1,
    paymentOrderId: 2,
    expectedPayload: presentPayment(payment).qrPayload,
  };
  const title = "Žďárský ples";
  const orderData = { name: "Jana", surname: "Malá", lang: "cs" };
  const formData = { payment_message: { type: "occasion_title" } };
  const collectionAction = { method: "bank", purpose: "collect_payment", allowed: true };
  const account = { creditor_name: "Spolek pořadatelů" };
  const calls: string[] = [];
  const readOrder = async (name: string, params: Record<string, unknown>) => {
    calls.push(name);
    if (name === "get_customer_order_overview") {
      assertEquals(params, { p_token: token, p_order_id: 1 });
      return {
        data: { code: 200, root: { title }, orders: [
          { id: 2, payment: { method: "bank", instructionsAvailable: true, dueNow: 150, qrPayment: payment } },
        ] },
        error: null,
      };
    }
    assertEquals(name, "get_order_details_for_email");
    assertEquals(params, { p_order_id: 2 });
    return {
      data: { code: 200, data: { order: { data: orderData }, form_data: formData, payment_info: { collectionAction }, bank_account: account } },
      error: null,
    };
  };

  assertEquals(await orderPaymentArtwork({ ...input, token: "bad" }, readOrder), null);
  assertEquals(calls, []);
  assertEquals(await orderPaymentArtwork({ ...input, paymentOrderId: 3 }, readOrder), null);
  assertEquals(await orderPaymentArtwork({ ...input, expectedPayload: "stale" }, readOrder), null);
  assertEquals(calls, ["get_customer_order_overview", "get_customer_order_overview"]);
  const artwork = await orderPaymentArtwork(input, readOrder);
  const email = await generateQrCode(
    { ...payment, ...account, payment_method: "bank", collectionAction },
    { data: orderData, form: { data: formData } },
    title,
    "cs",
  );
  assertEquals(artwork, Buffer.from(email).toString("base64"));
});

type EdgeHandler = (request: Request) => Response | Promise<Response>;

const testEnvironment = {
  SUPABASE_URL: "https://edge-test.invalid",
  SUPABASE_ANON_KEY: "edge-test-anon-key",
  SUPABASE_SERVICE_ROLE_KEY: "edge-test-service-role-key",
  DEFAULT_EMAIL: "noreply@example.invalid",
  PROJECT_URL: "https://edge-test.invalid",
  FESTAPP_MCP_TENANTS_JSON: JSON.stringify([{ tenantId: "fixture", tenantOrigin: "https://tenant.invalid",
    issuer: "https://mcp.invalid", organizationId: 3, brokerSecret: "s".repeat(43) }]),
  FESTAPP_ALLOWED_WEB_ORIGINS: "https://app.example.invalid",
  GOOGLE_WALLET_ALLOWED_ORIGINS: "https://app.example.invalid",
  NOTIFY_WEBHOOK_TOKEN: "edge-test-webhook-token",
};

const handlers = new Map<string, EdgeHandler>();

async function loadHandler(name: string): Promise<EdgeHandler> {
  const cached = handlers.get(name);
  if (cached) return cached;
  const originalServe = Deno.serve;
  const previousEnvironment = Object.fromEntries(
    Object.keys(testEnvironment).map((key) => [key, Deno.env.get(key)]),
  );
  let captured: EdgeHandler | undefined;
  Deno.serve = ((first: unknown, second?: unknown) => {
    captured = (typeof first === "function" ? first : second) as EdgeHandler;
    return {
      addr: { transport: "tcp", hostname: "127.0.0.1", port: 0 },
      finished: Promise.resolve(),
      shutdown: () => Promise.resolve(),
      ref: () => {},
      unref: () => {},
    } as unknown as Deno.HttpServer;
  }) as typeof Deno.serve;
  try {
    for (const [key, value] of Object.entries(testEnvironment)) {
      Deno.env.set(key, value);
    }
    await import(`../${name}/index.ts?edge-entrypoint-test=${name}`);
  } finally {
    Deno.serve = originalServe;
    for (const [key, value] of Object.entries(previousEnvironment)) {
      if (value === undefined) Deno.env.delete(key);
      else Deno.env.set(key, value);
    }
  }
  assertExists(captured, `${name} did not register an HTTP handler`);
  handlers.set(name, captured);
  return captured;
}

const optionEntrypoints = [
  "delete-order",
  "report-exchange-rates",
  "process-email-queue",
  "sale-opening-notifications",
  "email-confirmation-status",
  "preview-ticket-layout",
  "occasion-setup-email-preview",
  "cancel-reception-registration",
  "confirm-account-deletion",
  "download-ticket",
  "exchange-login-qr",
  "exchange-sign-in-code",
  "fetch-http-data",
  "fetch-transactions",
  "generate-order-agreement",
  "register",
  "request-account-deletion",
  "send-app-links",
  "send-custom-email",
  "buyer-email",
  "send-occasion-team-invitations",
  "send-email",
  "send-reset-password-link",
  "send-sign-in-code",
  "manage-member-access",
  "send-ticket-order",
  "wix-checkout-context",
  "waitlist-commands",
  "customer-order-access",
  "send-tickets",
  "prepare-ticket-batch-document",
];

Deno.test("checkout QR uses the saved form message from order details", async () => {
  const title = "Žďárský ples";
  const buyer = { name: "Jana", surname: "Malá" };
  const payment = {
    id: 8,
    payment_method: "bank",
    amount: 490,
    deposit_amount: 150,
    currency_code: "CZK",
    variable_symbol: "123456789",
    account_number: "CZ6508000000192000145399",
  };
  const originalFetch = globalThis.fetch;
  let messageType = "occasion_title";
  let detailReads = 0;
  globalThis.fetch = (input, _init) => {
    const url = new URL(input instanceof Request ? input.url : String(input));
    assertEquals(url.origin, "https://edge-test.invalid");
    switch (url.pathname) {
      case "/rest/v1/rpc/create_ticket_order_client_sync_v1":
        return Promise.resolve(Response.json({
          data: {
            code: 200,
            order: {
              id: 7,
              order_symbol: "1A2C3E4F5G",
              data: buyer,
              occasion: { id: 11, title, organization: 3 },
              payment_info: payment,
            },
          },
        }));
      case "/rest/v1/rpc/get_order_details_for_email":
        detailReads++;
        return Promise.resolve(Response.json({
          code: 200,
          data: {
            order: { id: 7, data: buyer },
            occasion: { title, locale: "cs" },
            form_data: { payment_message: { type: messageType } },
            payment_info: {
              ...payment,
              collectionAction: { method: "bank", purpose: "collect_payment", allowed: true },
            },
          },
        }));
      case "/rest/v1/rpc/get_external_services":
        return Promise.resolve(Response.json([]));
      case "/rest/v1/rpc/get_order_email_overview_source_v1":
        return Promise.resolve(Response.json(null));
      case "/rest/v1/rpc/create_email_confirmation_receipt":
        return Promise.resolve(Response.json(false));
      default:
        throw new Error(`Unexpected fixture request: ${url.pathname}`);
    }
  };
  try {
    const handler = await loadHandler("send-ticket-order");
    for (const [type, message] of [
      ["occasion_title", title],
      ["none", null],
      ["name_surname", "Jana Malá"],
    ] as const) {
      messageType = type;
      for (const artwork of [true, false]) {
        const response = await handler(new Request("https://edge-test.invalid", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({
            orderDetails: { lang: "cs" },
            commandId: crypto.randomUUID(),
            clientId: crypto.randomUUID(),
            paymentQrArtwork: artwork,
          }),
        }));
        assertEquals(response.status, 200);
        const result = await response.json();
        assertEquals(result.code, 200);
        const qr = result.payment_qr;
        assertExists(qr);
        const field = qr.payload.match(/(?:^|\*)MSG:([^*]+)/)?.[1];
        assertEquals(field ? decodeURIComponent(field) : null, message);
        assertEquals(qr.amount, 150);
        assertEquals(qr.reference, "123456789");
        assertEquals(Boolean(qr.png_base64), artwork);
      }
    }
    assertEquals(detailReads, 6);
  } finally {
    globalThis.fetch = originalFetch;
  }
});

Deno.test("send-ticket-order rejects invalid JSON bodies before order or provider work", async () => {
  const handler = await loadHandler("send-ticket-order");
  const originalFetch = globalThis.fetch;
  let externalCalls = 0;
  globalThis.fetch = (() => {
    externalCalls++;
    throw new Error("Invalid input must not reach external services");
  }) as typeof fetch;
  try {
    for (const body of ["", "   ", '{"orderDetails":', "not-json", "null", "[]", '"text"', "42", "true"]) {
      const response = await handler(new Request("https://edge-test.invalid", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body,
      }));
      assertEquals(response.status, 400, `body: ${JSON.stringify(body)}`);
      assertEquals(await response.json(), { code: 400, errorCode: "INVALID_TICKET_ORDER_INTENT" });
      assertEquals(response.headers.get("Access-Control-Allow-Origin"), "*");
      assertEquals(response.headers.get("Cache-Control"), "no-store");
    }
    assertEquals(externalCalls, 0);
  } finally {
    globalThis.fetch = originalFetch;
  }
});

for (const name of optionEntrypoints) {
  Deno.test(`${name} registers a reachable CORS preflight`, async () => {
    const handler = await loadHandler(name);
    const response = await handler(
      new Request("https://edge-test.invalid", {
        method: "OPTIONS",
        headers: { origin: "https://app.example.invalid" },
      }),
    );
    assertEquals(response.status, 200);
  });
}

Deno.test("notify rejects an unauthenticated public request", async () => {
  const handler = await loadHandler("notify");
  const response = await handler(new Request("https://edge-test.invalid"));
  assertEquals(response.status, 401);
});

Deno.test("agreement PDF rejects an absent or disabled contract feature before reading assets", async () => {
  const handler = await loadHandler("generate-order-agreement");
  const originalFetch = globalThis.fetch;
  const previousUrl = Deno.env.get("SUPABASE_URL");
  const previousKey = Deno.env.get("SUPABASE_ANON_KEY");
  const calls: string[] = [];
  let features: unknown;
  try {
    Deno.env.set("SUPABASE_URL", testEnvironment.SUPABASE_URL);
    Deno.env.set("SUPABASE_ANON_KEY", testEnvironment.SUPABASE_ANON_KEY);
    globalThis.fetch = (input) => {
      const url = new URL(input instanceof Request ? input.url : String(input));
      calls.push(url.pathname);
      assertEquals(url.pathname, "/rest/v1/rpc/get_order_agreement_data_v1");
      return Promise.resolve(Response.json({
        code: 200,
        data: { occasion: { features } },
        abuseLimits: {
          "document.input.bytes": 4096,
          "document.asset.bytes": 4096,
          "document.output.bytes": 4096,
          "document.output.pages": 1,
        },
      }));
    };
    for (features of [[], [{ code: "contract", is_enabled: false }]]) {
      const response = await handler(new Request("https://edge-test.invalid", {
        method: "POST",
        headers: { Authorization: "Bearer authorized-order-editor" },
        body: JSON.stringify({ orderId: 7 }),
      }));
      assertEquals(response.status, 403);
      assertEquals(await response.json(), { error: "Agreement feature is disabled" });
    }
    assertEquals(calls, Array(2).fill("/rest/v1/rpc/get_order_agreement_data_v1"));
  } finally {
    globalThis.fetch = originalFetch;
    if (previousUrl === undefined) Deno.env.delete("SUPABASE_URL");
    else Deno.env.set("SUPABASE_URL", previousUrl);
    if (previousKey === undefined) Deno.env.delete("SUPABASE_ANON_KEY");
    else Deno.env.set("SUPABASE_ANON_KEY", previousKey);
  }
});

Deno.test("download-ticket rejects invalid input before privileged reads", async () => {
  const handler = await loadHandler("download-ticket");
  const response = await handler(
    new Request("https://edge-test.invalid", {
      method: "POST",
      body: "{}",
    }),
  );
  assertEquals(response.status, 400);
});

Deno.test("fetch-transactions rejects a missing occasion before privileged reads", async () => {
  const handler = await loadHandler("fetch-transactions");
  const response = await handler(
    new Request("https://edge-test.invalid", {
      method: "POST",
      headers: { Authorization: "Bearer edge-test-identity" },
      body: "{}",
    }),
  );
  assertEquals(response.status, 400);
});

Deno.test("request-account-deletion requires a bearer identity", async () => {
  const handler = await loadHandler("request-account-deletion");
  const response = await handler(
    new Request("https://edge-test.invalid", {
      method: "POST",
      body: "{}",
    }),
  );
  assertEquals(response.status, 401);
});

Deno.test("buyer-email registered route denies a missing JWT", async () => {
  const handler = await loadHandler("buyer-email");
  const response = await handler(
    new Request("https://edge-test.invalid", { method: "POST", body: "{}" }),
  );
  assertEquals(response.status, 401);
});

Deno.test("send-custom-email rejects arbitrary destination and HTML even with a bearer", async () => {
  const handler = await loadHandler("send-custom-email");
  const response = await handler(
    new Request("https://edge-test.invalid", {
      method: "POST",
      headers: { authorization: "Bearer fixture" },
      body: JSON.stringify({ email: "fixture@example.com", template: { occasion: 1, html: "<p>Message</p>" }, subs: {} }),
    }),
  );
  assertEquals(response.status, 400);
});

Deno.test("send-reset-password-link rejects malformed JSON without account disclosure", async () => {
  const handler = await loadHandler("send-reset-password-link");
  const response = await handler(
    new Request("https://edge-test.invalid", {
      method: "POST",
      headers: { origin: "https://app.example.invalid" },
      body: "{",
    }),
  );
  assertEquals(response.status, 400);
  assertEquals(await response.json(), { accepted: true });
});

Deno.test("access recovery falls back to password setup without exposing the selected path", async () => {
  const handler = await loadHandler("send-reset-password-link");
  const { supabaseAdmin } = await import("./supabaseUtil.ts");
  const originalRpc = supabaseAdmin.rpc;
  const originalFrom = supabaseAdmin.from;
  try {
    for (const [email, mode, passkeyPath, expected] of [
      ["first@example.invalid", "lost_passkey", false, ["route", "password"]],
      ["key@example.invalid", "lost_passkey", true, ["route"]],
      ["unknown@example.invalid", "lost_passkey", null, []],
      ["first@example.invalid", undefined, false, ["password"]],
    ] as const) {
      const calls: string[] = [];
      supabaseAdmin.rpc = ((name: string) => {
        if (name === "consume_auth_abuse_v1") return { data: true };
        if (name === "resolve_password_reset_account_v1") {
          return {
            data: {
              email: passkeyPath === null ? null : email,
              userId: passkeyPath === null ? null : "fixture-user",
              quotaEmail: email,
            },
          };
        }
        if (name === "request_access_passkey_recovery_v1") {
          calls.push("route");
          return { data: passkeyPath };
        }
        if (name === "get_user_delivery_email") return { data: email };
        if (name === "admit_email_preparation_v1") {
          calls.push("password");
          return { data: false };
        }
        throw new Error(`Unexpected RPC ${name}`);
      }) as unknown as typeof originalRpc;
      supabaseAdmin.from = ((name: string) => {
        assertEquals(name, "organizations");
        return { select: () => ({ eq: () => ({
          single: () => ({ data: { data: { DEFAULT_URL: "https://app.example.invalid" } } }),
        }) }) };
      }) as unknown as typeof originalFrom;
      const response = await handler(new Request("https://edge-test.invalid", {
        method: "POST",
        body: JSON.stringify({ email, organization: 8, recovery: mode }),
      }));
      assertEquals(response.status, 200);
      assertEquals(await response.json(), { accepted: true });
      assertEquals(calls, [...expected]);
    }
  } finally {
    supabaseAdmin.rpc = originalRpc;
    supabaseAdmin.from = originalFrom;
  }
});

Deno.test("send-sign-in-code rejects invalid identities before changing a password", async () => {
  const handler = await loadHandler("send-sign-in-code");
  const response = await handler(
    new Request("https://edge-test.invalid", {
      method: "POST",
      body: "{}",
    }),
  );
  assertEquals(response.status, 401);
});

Deno.test("send-tickets rejects invalid input before privileged reads", async () => {
  const handler = await loadHandler("send-tickets");
  const response = await handler(
    new Request("https://edge-test.invalid", {
      method: "POST",
      body: "{}",
    }),
  );
  assertEquals(response.status, 400);
});


Deno.test("preview rejects missing JWT before privileged work", async () => {
  const response = await (await loadHandler("preview-ticket-layout"))(
    new Request("https://edge-test.invalid", { method: "POST", body: "{}" }),
  );
  assertEquals(response.status, 401);
});

for (
  const name of [
    "google-auth-start",
    "google-auth-callback",
    "google-auth-complete",
  ]
) {
  Deno.test(`${name} registers but stays unavailable without private OAuth inputs`, async () => {
    const handler = await loadHandler(name);
    const response = await handler(
      new Request("https://edge-test.invalid", { method: "POST", body: "{}" }),
    );
    assertEquals(response.status, 400);
    assertEquals(await response.json(), { error: "provider_unavailable" });
    assertEquals(response.headers.get("Cache-Control"), "no-store");
  });
}

for (
  const name of [
    "process-email-queue",
    "email-provider-events",
    "auth-email-hook",
  ]
) {
  Deno.test(`${name} rejects an untrusted request before privileged work`, async () => {
    const handler = await loadHandler(name);
    const response = await handler(
      new Request("https://edge-test.invalid", { method: "POST", body: "{}" }),
    );
    assertEquals(response.status >= 400, true);
  });
}
Deno.test("confirmation status needs an opaque capability, never an order ID", async () => {
  const handler = await loadHandler("email-confirmation-status");
  const response = await handler(
    new Request("https://edge-test.invalid", {
      method: "POST",
      body: JSON.stringify({ orderId: 1 }),
    }),
  );
  assertEquals(response.status, 403);
});

for (const name of ["bank-sync-manage", "bank-sync-reconcile", "notification-center-maintain", "process-notification-center", "process-meta-purchases"]) {
  Deno.test(`${name} rejects missing authorization before bank access`, async () => {
    const handler = await loadHandler(name);
    const response = await handler(new Request("https://edge-test.invalid", {method:"POST",body:"{}"}));
    assertEquals(response.status, 401);
  });
}

Deno.test("waitlist-commands rejects malformed command before privileged reads", async () => {
  const handler = await loadHandler("waitlist-commands");
  const response = await handler(new Request("https://edge-test.invalid", { method: "POST", body: "{}" }));
  assertEquals(response.status, 400);
  assertEquals(await response.json(), { code: 400, error: "invalid_waitlist_command" });
  assertEquals(response.headers.get("Cache-Control"), "no-store");
  assertEquals(response.headers.get("Referrer-Policy"), "no-referrer");
});

for (const operation of ["send", "cancel"]) {
  Deno.test(`waitlist-commands requires an editor identity for ${operation}`, async () => {
    const handler = await loadHandler("waitlist-commands");
    const response = await handler(new Request("https://edge-test.invalid", {
      method: "POST", body: JSON.stringify({ operation, payload: {},
        commandId: "cc000000-0000-0000-0000-000000000001", clientId: "cc000000-0000-0000-0000-000000000002" }),
    }));
    assertEquals(response.status, 401);
    assertEquals(await response.json(), { code: 401, error: "unauthorized" });
  });
}

Deno.test("waitlist-commands rejects GET without consuming an offer", async () => {
  const handler = await loadHandler("waitlist-commands");
  const response = await handler(new Request("https://edge-test.invalid", { method: "GET" }));
  assertEquals(response.status, 405);
  assertEquals(await response.json(), { error: "method_not_allowed" });
});

Deno.test("exchange-sign-in-code rejects GET before privileged work", async () => {
  const response = await (await loadHandler("exchange-sign-in-code"))(new Request("https://edge-test.invalid"));
  assertEquals(response.status, 405);
  assertEquals(await response.json(), {});
  assertEquals(response.headers.get("Cache-Control"), "no-store");
});

Deno.test("exchange-sign-in-code bounds payload before privileged work", async () => {
  const response = await (await loadHandler("exchange-sign-in-code"))(new Request("https://edge-test.invalid", {
    method: "POST", body: "x".repeat(1025),
  }));
  assertEquals(response.status, 400);
  assertEquals(await response.json(), {});
});

Deno.test("exchange-sign-in-code hides invalid proof and account existence", async () => {
  const handler = await loadHandler("exchange-sign-in-code");
  // This entrypoint resolves its clients at request time, after loadHandler has
  // restored process environment. Keep synthetic inputs scoped to this call.
  const keys = ["SUPABASE_URL", "SUPABASE_ANON_KEY", "SUPABASE_SERVICE_ROLE_KEY"] as const;
  const previous = keys.map((key) => Deno.env.get(key));
  try {
    keys.forEach((key) => Deno.env.set(key, testEnvironment[key]));
    const response = await handler(new Request("https://edge-test.invalid", { method: "POST", body: "{}" }));
    assertEquals(response.status, 200);
    assertEquals(await response.json(), {});
    assertEquals(response.headers.get("Cache-Control"), "no-store");
  } finally {
    keys.forEach((key, index) => {
      if (previous[index] === undefined) Deno.env.delete(key);
      else Deno.env.set(key, previous[index]!);
    });
  }
});

Deno.test("first ticket delivery joins the paid intent while explicit resend gets a new identity", async () => {
  const handler = await loadHandler("send-tickets");
  const { supabaseAdmin } = await import("./supabaseUtil.ts");
  const originalRpc = supabaseAdmin.rpc;
  const enqueues: Record<string, unknown>[] = [];
  let state = "accepted";
  let limit = false;
  supabaseAdmin.rpc = ((name: string, args: Record<string, unknown>) => {
    let data: unknown;
    if (name === "get_order_details_for_email") {
      data = {
        code: 200,
        data: {
          order: { id: 42, data: { email: "regression@example.invalid" } },
          occasion: { id: 7, organization: 3, unit: 8 },
        },
      };
    } else if (name === "is_demo_occasion") data = false;
    else if (name === "check_request_secret") data = true;
    else if (name === "enqueue_order_email") {
      enqueues.push(args);
      if (limit) {
        return Promise.resolve({ data: null, error: {
          code: "PT429",
          details: JSON.stringify({ ruleKey: "email.ordinary.recipient.day", retryAfterSeconds: 3600 }),
        } });
      }
      data = { message_id: "fixture-message", state };
    } else throw new Error("Unexpected RPC: " + name);
    return Promise.resolve({ data, error: null });
  }) as unknown as typeof supabaseAdmin.rpc;
  const send = (firstDelivery = false) =>
    handler(new Request("https://edge-test.invalid", {
      method: "POST",
      body: JSON.stringify({
        orderId: 42,
        email: "regression@example.invalid",
        requestSecret: "fixture-secret",
        requestId: "fixture-click",
        firstDelivery,
      }),
    }));
  try {
    assertEquals((await send(true)).status, 200);
    assertEquals((await send()).status, 200);
    assertEquals(
      enqueues[0].p_request,
      undefined,
      "First delivery must reuse the automatic paid generation",
    );
    assertEquals(
      enqueues[1].p_request,
      "resend:fixture-click:42:regression@example.invalid",
    );
    limit = true;
    const limited = await send();
    assertEquals(limited.status, 429);
    assertEquals(limited.headers.get("Retry-After"), "3600");
    assertEquals(await limited.json(), {
      code: 429, errorCode: "ABUSE_LIMIT_EXCEEDED",
      limitReason: "email_recipient", retryAfterSeconds: 3600,
    });
    limit = false;
    state = "retry_wait";
    const queued = await send();
    assertEquals(queued.status, 202);
    assertEquals((await queued.json()).code, 202);
    for (const terminal of ["unknown", "dead"]) {
      state = terminal;
      assertEquals((await send()).status, 409);
    }
  } finally {
    supabaseAdmin.rpc = originalRpc;
  }
});

Deno.test("customer-order-access rejects unsafe methods and malformed scope without privileged work", async () => {
  const handler = await loadHandler("customer-order-access");
  const get = await handler(new Request("https://edge-test.invalid"));
  assertEquals(get.status, 405);
  const invalid = await handler(new Request("https://edge-test.invalid", {method: "POST", body: "{}"}));
  assertEquals(invalid.status, 403);
  assertEquals(invalid.headers.get("Cache-Control"), "no-store");
  assertEquals(invalid.headers.get("Referrer-Policy"), "no-referrer");
  const reissue = await handler(new Request("https://edge-test.invalid", {method: "POST", body: JSON.stringify({
    commandId: "cc000000-0000-0000-0000-000000000001", reissue: true,
  })}));
  assertEquals(reissue.status, 403);
  const admin = await handler(new Request("https://edge-test.invalid", {method: "POST", body: JSON.stringify({
    commandId: "cc000000-0000-0000-0000-000000000001", admin: true, orderId: 12,
    actor: "11111111-1111-1111-1111-111111111111",
  })}));
  assertEquals(admin.status, 403);
});

Deno.test("customer-order-access distinguishes unavailable overview from invalid scope", async () => {
  const handler = await loadHandler("customer-order-access");
  const { supabaseAdmin } = await import("./supabaseUtil.ts");
  const original = supabaseAdmin.rpc;
  try {
    for (const [message, status, errorCode] of [
      ["OVERVIEW_REISSUE_REQUIRED", 410, "OVERVIEW_UNAVAILABLE"],
      ["INVALID_CAPABILITY", 403, "INVALID_CAPABILITY"],
    ] as const) {
      supabaseAdmin.rpc = (() => Promise.resolve({
        data: null, error: { message },
      })) as unknown as typeof supabaseAdmin.rpc;
      const response = await handler(new Request("https://edge-test.invalid", {
        method: "POST",
        body: JSON.stringify({
          commandId: "cc000000-0000-0000-0000-000000000001",
          offerId: "dd000000-0000-0000-0000-000000000001",
          token: "a".repeat(64),
        }),
      }));
      assertEquals(response.status, status);
      assertEquals(await response.json(), { code: status, errorCode });
    }
  } finally {
    supabaseAdmin.rpc = original;
  }
});

Deno.test("customer ticket download returns a readable one-page PDF", async () => {
  const handler = await loadHandler("download-ticket");
  const { supabaseAdmin } = await import("./supabaseUtil.ts");
  const { PDFDocument } = await import("npm:pdf-lib");
  const originalRpc = supabaseAdmin.rpc;
  const token = "a".repeat(64);
  try {
    supabaseAdmin.rpc = ((name: string, args: unknown) => {
      if (name === "get_products_and_types") {
        assertEquals(args, { p_occasion_id: 3 });
        return Promise.resolve({ data: { products: [], product_types: [] }, error: null });
      }
      assertEquals(name, "get_customer_ticket_document_data_v1");
      assertEquals(args, { p_token: token, p_order_id: 1, p_ticket: 7 });
      return Promise.resolve({
        error: null,
        data: {
          ticket: { id: 7, ticket_symbol: "TESTTICKET", state: "paid", currency_code: "CZK", price: 500 },
          occasion: { id: 3, title: "Test concert" },
          order_data: {},
          abuseLimits: {
            "document.input.bytes": 1024 * 1024,
            "document.asset.bytes": 1024 * 1024,
            "document.output.bytes": 1024 * 1024,
            "document.output.pages": 1,
          },
        },
      });
    }) as unknown as typeof supabaseAdmin.rpc;
    const response = await handler(new Request("https://edge-test.invalid", {
      method: "POST",
      body: JSON.stringify({ token, orderId: 1, ticketId: 7 }),
    }));
    assertEquals(response.status, 200);
    assertEquals(response.headers.get("Cache-Control"), "no-store");
    const { file, filename } = await response.json();
    assertEquals(filename, "ticket_TESTTICKET.pdf");
    const pdf = await PDFDocument.load(file);
    assertEquals(pdf.getPageCount(), 1);
  } finally {
    supabaseAdmin.rpc = originalRpc;
  }
});

Deno.test("customer ticket download rejects foreign tickets before details or PDF work", async () => {
 const handler=await loadHandler("download-ticket");
 const {supabaseAdmin}=await import('./supabaseUtil.ts');
 const previousRpc=supabaseAdmin.rpc,reads:string[]=[];
 try {
  supabaseAdmin.rpc=((name:string,args:unknown)=>{
   reads.push(name);
   if(name!=='get_customer_ticket_document_data_v1')throw new Error('Unexpected privileged read');
   assertEquals(args,{p_token:'a'.repeat(64),p_order_id:1,p_ticket:7});
   return Promise.resolve({data:null,error:null});
  }) as unknown as typeof supabaseAdmin.rpc;
  const response=await handler(new Request('https://edge-test.invalid',{method:'POST',body:JSON.stringify({ticketId:7,orderId:1,token:'a'.repeat(64)})}));
  assertEquals(response.status,403);assertEquals(response.headers.get('Cache-Control'),'no-store');
  assertEquals(reads,['get_customer_ticket_document_data_v1']);
  const missing=await handler(new Request('https://edge-test.invalid',{method:'POST',body:JSON.stringify({ticketId:7})}));
  assertEquals(missing.status,401);assertEquals(reads.length,1);
 } finally {supabaseAdmin.rpc=previousRpc;}
});

Deno.test("delete-order rejects missing authorization before privileged work", async () => {
  const handler = await loadHandler("delete-order");
  const response = await handler(new Request("https://edge-test.invalid", {
    method: "POST", body: "{}",
  }));
  assertEquals(response.status, 401);
});

Deno.test("delete-order requires explicit invoice opt-in and valid command identity", async () => {
  const handler = await loadHandler("delete-order");
  for (const body of [{}, { orderId: 1, commandId: "invalid", deleteFakturoidInvoice: true },
    { orderId: 1, commandId: "12345678-1234-4234-8234-123456789012", deleteFakturoidInvoice: false }]) {
    const response = await handler(new Request("https://edge-test.invalid", {
      method: "POST", headers: { authorization: "Bearer invalid" }, body: JSON.stringify(body),
    }));
    assertEquals(response.status, 400);
  }
});

Deno.test("send-occasion-team-invitations requires a bearer identity before privileged reads", async () => {
  const handler = await loadHandler("send-occasion-team-invitations");
  const response = await handler(
    new Request("https://edge-test.invalid", {
      method: "POST",
      body: JSON.stringify({ draftId: "b4d54cd6-865a-448a-b9da-f260ea7e9631" }),
    }),
  );
  assertEquals(response.status, 401);
});

Deno.test("MCP session exchange entrypoint rejects a foreign origin without privileged work", async () => {
  const handler = await loadHandler("mcp-session-exchange");
  const result = await handler(new Request("https://edge-test.invalid/mcp-session-exchange", {
    method: "POST", headers: { Origin: "https://evil.invalid", "Content-Type": "application/json" },
    body: "{}",
  }));
  assertEquals(result.status, 403);
});

// Hidden rollout must fail closed when Stripe credentials are absent.
for (const name of ["stripe-connect", "stripe-connect-callback", "stripe-checkout", "stripe-return", "stripe-webhook"]) {
  Deno.test(`${name} registers and rejects an unconfigured runtime`, async () => {
    const handler = await loadHandler(name);
    const response = await handler(new Request("https://edge-test.invalid", {method: "POST", body: "{}"}));
    assertEquals(response.status, 503);
    assertEquals((await response.json()).error, "stripe_not_configured");
  });
}
for (const name of ["stripe-reconcile", "payment-reconcile"]) Deno.test(`${name} registers and rejects non-POST requests before runtime access`, async () => {
  const handler = await loadHandler(name);
  const response = await handler(new Request("https://edge-test.invalid"));
  assertEquals(response.status, 405);
});

for (const name of ["stripe-connect", "stripe-connect-callback"]) {
  Deno.test(`${name} exposes unconfigured state to the browser after preflight`, async () => {
    const handler = await loadHandler(name);
    const preflight = await handler(new Request("https://edge-test.invalid", {
      method: "OPTIONS", headers: {origin: "https://app.example.invalid"},
    }));
    assertEquals(preflight.status, 204);
    assertEquals(preflight.headers.get("access-control-allow-origin"), "*");
    const response = await handler(new Request("https://edge-test.invalid", {
      method: "POST", body: "{}", headers: {origin: "https://app.example.invalid"},
    }));
    assertEquals(response.status, 503);
    assertEquals(response.headers.get("access-control-allow-origin"), "*");
    assertEquals(response.headers.get("cache-control"), "no-store");
    assertEquals((await response.json()).error, "stripe_not_configured");
  });
}

Deno.test("batch export requires authorization and rejects unknown formats before document access", async () => {
  const handler = await loadHandler("prepare-ticket-batch-document");
  const body = JSON.stringify({batchId: "ba000000-0000-0000-0000-000000000001", format: "other"});
  const unauthenticated = await handler(new Request("https://edge-test.invalid", {method:"POST",body}));
  assertEquals(unauthenticated.status,401);
  const invalid = await handler(new Request("https://edge-test.invalid", {method:"POST",headers:{Authorization:"Bearer invalid"},body}));
  assertEquals(invalid.status,400);
});

for (const name of ['payment-connect','payment-checkout','payment-return']) {
  Deno.test(`${name} registers, preflights and rejects an uninstalled connector before provider work`,async()=>{
    const handler=await loadHandler(name);
    const preflight=await handler(new Request('https://edge-test.invalid/'+name,{method:'OPTIONS'}));
    assertEquals(preflight.status,204);
    const response=await handler(new Request('https://edge-test.invalid/'+name,{method:'POST',body:JSON.stringify({provider:'uninstalled',token:'a'.repeat(64)})}));
    assertEquals(response.status,400);
    assertEquals((await response.json()).error,'payment_connector_unavailable');
  });
}
Deno.test('payment-webhook rejects unsafe methods and uninstalled providers without accepting their events',async()=>{
  const handler=await loadHandler('payment-webhook');
  assertEquals((await handler(new Request('https://edge-test.invalid/payment-webhook',{method:'GET'}))).status,405);
  assertEquals((await handler(new Request('https://edge-test.invalid/payment-webhook?provider=uninstalled',{method:'POST',body:'{}'}))).status,503);
});

for (const [name, method, expectedStatus] of [
  ["payment-operation", "POST", 401],
  ["ticket-wallet", "GET", 405],
  ["apple-wallet", "GET", 404],
  ["sync-ticket-wallet", "POST", 401],
] as const) {
  Deno.test(`${name} registers a guarded handler before privileged I/O`, async () => {
    const originalFetch = globalThis.fetch;
    let externalCalls = 0;
    globalThis.fetch = (() => {
      externalCalls++;
      throw new Error("Rejected requests must not reach privileged services");
    }) as typeof fetch;
    try {
      const handler = await loadHandler(name);
      const response = await handler(new Request("https://edge-test.invalid", {
        method,
        headers: {origin: "https://app.example.invalid"},
        ...(method === "POST" ? {body: "{}"} : {}),
      }));
      assertEquals(response.status, expectedStatus);
      assertEquals(response.headers.get("Cache-Control"), "no-store");
      assertEquals(externalCalls, 0);
    } finally {
      globalThis.fetch = originalFetch;
    }
  });
}

Deno.test("notification maintenance rejects unsupported and oversized requests before SQL", async () => {
  const handler = await loadHandler("notification-center-maintain");
  assertEquals((await handler(new Request("https://edge-test.invalid"))).status, 405);
  assertEquals((await handler(new Request("https://edge-test.invalid", {
    method: "POST", body: "x".repeat(4097),
  }))).status, 413);
});
