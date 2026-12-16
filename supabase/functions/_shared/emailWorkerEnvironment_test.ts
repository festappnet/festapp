import { assertEquals } from "jsr:@std/assert@1";
import { emailWorkerEnvironment } from "./emailWorkerEnvironment.ts";

Deno.test("only the queue worker receives SES credentials; producers and feedback retain their own inputs", () => {
  const environment = {
    EMAIL_SES_ACCESS_KEY_ID: "fixture-access",
    EMAIL_SES_SECRET_ACCESS_KEY: "fixture-secret",
    EMAIL_SES_SESSION_TOKEN: "fixture-session",
    EMAIL_SES_REGION: "fixture-region",
    WEBMAIL_STORAGE_URL: "https://mail.example.invalid",
    WEBMAIL_STORAGE_TOKEN: "fixture-mail-token",
    EMAIL_PAYLOAD_KEY: "fixture-payload",
    EMAIL_SNS_TOPIC_ARN: "fixture-topic",
    AUTH_EMAIL_HOOK_SECRET: "fixture-hook",
  };
  assertEquals(
    Object.fromEntries(
      emailWorkerEnvironment("process-email-queue", environment),
    ),
    environment,
  );
  for (
    const service of [
      "send-custom-email",
      "auth-email-hook",
      "email-provider-events",
      "unknown-function",
    ]
  ) {
    assertEquals(
      Object.fromEntries(emailWorkerEnvironment(service, environment)),
      {
        ...(service === "auth-email-hook" ? { EMAIL_PAYLOAD_KEY: "fixture-payload" } : {}),
        EMAIL_SNS_TOPIC_ARN: "fixture-topic",
        AUTH_EMAIL_HOOK_SECRET: "fixture-hook",
      },
    );
  }
});

Deno.test("router Monitoring credentials never reach application workers", () => {
  assertEquals(emailWorkerEnvironment("process-email-queue", { FESTAPP_MONITORING_TOKEN: "private", FESTAPP_MONITORING_URL: "https://monitor.invalid", DEFAULT_EMAIL: "sender" }), [["DEFAULT_EMAIL", "sender"]]);
});

Deno.test('only the font rendering owners receive the dedicated font capability', () => {
  const environment = { TICKET_FONT_SERVICE_SECRET: 'font-fixture', DEFAULT_EMAIL: 'sender' };
  for (const service of ['download-ticket','preview-ticket-layout','process-email-queue','ticket-transfer']) {
    assertEquals(Object.fromEntries(emailWorkerEnvironment(service,environment)), environment);
  }
  for (const service of ['confirm-account-deletion','send-tickets','unknown']) {
    assertEquals(Object.fromEntries(emailWorkerEnvironment(service,environment)), {DEFAULT_EMAIL:'sender'});
  }
});

Deno.test('only account confirmation receives the dedicated asset deletion capability', () => {
  const environment = { ASSET_CLEANUP_SERVICE_SECRET: 'delete-fixture', DEFAULT_EMAIL: 'sender' };
  assertEquals(Object.fromEntries(emailWorkerEnvironment('confirm-account-deletion', environment)), environment);
  for (const service of ['request-account-deletion','process-email-queue','download-ticket','unknown']) {
    assertEquals(Object.fromEntries(emailWorkerEnvironment(service, environment)), { DEFAULT_EMAIL: 'sender' });
  }
});

Deno.test('only the first-party MCP broker receives the protected tenant registry', () => {
  const environment = { FESTAPP_MCP_TENANTS_JSON: 'secret registry', DEFAULT_EMAIL: 'sender' };
  assertEquals(Object.fromEntries(emailWorkerEnvironment('mcp-session-exchange', environment)), environment);
  for (const service of ['process-email-queue', 'google-auth-start',  'unknown']) {
    assertEquals(Object.fromEntries(emailWorkerEnvironment(service, environment)), { DEFAULT_EMAIL: 'sender' });
  }
});

Deno.test('only the subscription boundary receives Turnstile configuration', () => {
  const environment = {SALE_OPENING_TURNSTILE_SITE_KEY:'public',SALE_OPENING_TURNSTILE_SECRET_KEY:'private',SALE_OPENING_TURNSTILE_HOSTNAMES:'vstupenky.online',DEFAULT_EMAIL:'sender'};
  assertEquals(Object.fromEntries(emailWorkerEnvironment('sale-opening-notifications',environment)),environment);
  for (const service of ['process-email-queue','auth-email-hook','unknown-function']) {
    assertEquals(Object.fromEntries(emailWorkerEnvironment(service,environment)),{DEFAULT_EMAIL:'sender'});
  }
});

Deno.test('only Wallet owners receive signing credentials and only its public handler receives the origin allowlist', () => {
  const environment={GOOGLE_WALLET_SERVICE_ACCOUNT:'private-fixture',GOOGLE_WALLET_ALLOWED_ORIGINS:'https://tenant.invalid',DEFAULT_EMAIL:'sender'};
  assertEquals(Object.fromEntries(emailWorkerEnvironment('ticket-wallet',environment)),environment);
  assertEquals(Object.fromEntries(emailWorkerEnvironment('sync-ticket-wallet',environment)),{GOOGLE_WALLET_SERVICE_ACCOUNT:'private-fixture',DEFAULT_EMAIL:'sender'});
  for(const service of ['payment-operation','process-email-queue','send-custom-email','unknown'])
    assertEquals(Object.fromEntries(emailWorkerEnvironment(service,environment)),{DEFAULT_EMAIL:'sender'});
});

Deno.test('Apple signing inputs only reach Wallet adapters, never email or other provider workers',()=>{
 const environment={APPLE_WALLET_CREDENTIALS:'protected',APPLE_WALLET_WEB_SERVICE_URL:'https://api.festapp.net/functions/v1/apple-wallet',TICKET_WALLET_ALLOWED_ORIGINS:'https://vstupenky.online',DEFAULT_EMAIL:'sender'};
 assertEquals(Object.fromEntries(emailWorkerEnvironment('ticket-wallet',environment)),environment);
 for(const service of ['sync-ticket-wallet','apple-wallet'])assertEquals(Object.fromEntries(emailWorkerEnvironment(service,environment)),{APPLE_WALLET_CREDENTIALS:'protected',APPLE_WALLET_WEB_SERVICE_URL:environment.APPLE_WALLET_WEB_SERVICE_URL,DEFAULT_EMAIL:'sender'});
 for(const service of ['process-email-queue','send-custom-email','payment-operation','unknown'])assertEquals(Object.fromEntries(emailWorkerEnvironment(service,environment)),{DEFAULT_EMAIL:'sender'});
});

Deno.test("buyer email producer receives only its email payload key", () => {
  const environment = { EMAIL_PAYLOAD_KEY: "fixture-payload", EMAIL_SES_SECRET_ACCESS_KEY: "fixture-provider",
    AUTH_EMAIL_HOOK_SECRET: "fixture-hook", EMAIL_SNS_TOPIC_ARN: "fixture-feedback" };
  assertEquals(Object.fromEntries(emailWorkerEnvironment("buyer-email", environment)), { EMAIL_PAYLOAD_KEY: "fixture-payload" });
});

Deno.test("existing sealed order, payment and Wallet consumers retain the payload key", () => {
  const environment = { EMAIL_PAYLOAD_KEY: "fixture-payload" };
  for (const service of ["send-email", "send-ticket-order", "customer-order-access",
    "customer-order-changes", "waitlist-commands", "payment-checkout", "payment-webhook",
    "stripe-checkout", "stripe-return", "stripe-webhook", "sync-ticket-wallet", "apple-wallet"]) {
    assertEquals(Object.fromEntries(emailWorkerEnvironment(service, environment)), environment, service);
  }
  for (const service of ["unregistered", "send-tickets", "send-custom-email", "email-provider-events"]) {
    assertEquals(emailWorkerEnvironment(service, environment), [], service);
  }
});

Deno.test("only the CNB writer receives the rate-cache database credential among caller-scoped workers", () => {
  const publicInputs = {
    SUPABASE_URL: "https://api.fixture.invalid",
    SUPABASE_ANON_KEY: "fixture-public-key",
    DENO_TLS_CA_STORE: "system,mozilla",
  };
  for (const service of ["fetch-http-data", "probe-complianz", "report-exchange-rates"]) {
    const expected = { ...publicInputs, SUPABASE_FUNCTION_SLUG: service };
    assertEquals(Object.fromEntries(emailWorkerEnvironment(service, {
      ...expected,
      SUPABASE_SERVICE_ROLE_KEY: "fixture-service-role",
      SUPABASE_DB_URL: "fixture-database",
      JWT_SECRET: "fixture-signing-key",
      STRIPE_SECRET_KEY: "fixture-provider",
      DEFAULT_EMAIL: "unused-service-default",
      FUTURE_PRIVILEGED_INPUT: "fixture-unknown-secret",
    })), service === "report-exchange-rates"
      ? { ...expected, SUPABASE_SERVICE_ROLE_KEY: "fixture-service-role" }
      : expected);
  }
});

Deno.test("organizer SES provisioning and email delivery use separate credentials", () => {
  const provisioner = {
    EMAIL_SES_PROVISIONER_ACCESS_KEY_ID: "provision-access",
    EMAIL_SES_PROVISIONER_SECRET_ACCESS_KEY: "provision-secret",
    EMAIL_SES_PROVISIONER_SESSION_TOKEN: "provision-session",
  };
  const shared = { EMAIL_SES_ACCOUNT_ID: "123456789012", EMAIL_SES_REGION: "eu-central-1" };
  const sender = { EMAIL_SES_ACCESS_KEY_ID: "send-access", EMAIL_SES_SECRET_ACCESS_KEY: "send-secret" };
  const environment = { ...shared, ...provisioner, ...sender };
  assertEquals(Object.fromEntries(emailWorkerEnvironment("organizer-email-sender", environment)), { ...shared, ...provisioner });
  assertEquals(Object.fromEntries(emailWorkerEnvironment("process-email-queue", environment)), { ...shared, ...sender });
  assertEquals(emailWorkerEnvironment("newsletter", environment), []);
});
