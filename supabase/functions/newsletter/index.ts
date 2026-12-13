import { getSupabaseUser, supabaseAdmin } from "../_shared/supabaseUtil.ts";
import {
  emailPayloadHash,
  openEmail,
  sealEmail,
} from "../_shared/emailPayload.ts";
import {
  type NewsletterDraft,
  normalizeNewsletterDraft,
  renderNewsletter,
} from "../_shared/newsletterEmail.ts";

const headers = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Cache-Control": "no-store",
};
const response = (status: number, body: unknown) =>
  Response.json(body, { status, headers });
const invalid = () => response(400, { code: "newsletter_invalid_input" });
const isUUID = (v: unknown) =>
  typeof v === "string" &&
  /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(v);
const keys: Record<string, string[]> = {
  list: [],
  contacts: ["offset", "search"],
  exportContacts: ["afterId", "asOf", "organizerRevision"],
  saveContacts: [
    "organizerRevision",
    "contacts",
    "consentConfirmed",
    "updates",
    "removals",
  ],
  importContacts: ["contacts", "consentConfirmed"],
  updateContactNames: ["contactId", "firstName", "lastName"],
  removeContact: ["contactId"],
  get: ["campaignId"],
  status: ["campaignId"],
  deliveryPage: ["campaignId", "afterId", "limit", "search", "state"],
  deliveryDetail: ["campaignId", "recipientId"],
  stop: ["campaignId"],
  save: [
    "campaignId",
    "revision",
    "title",
    "formIds",
    "includeExternal",
    "senderId",
    "draft",
  ],
  preview: ["campaignId", "revision"],
  test: ["campaignId", "revision", "requestId"],
  confirm: [
    "campaignId",
    "revision",
    "requestId",
    "previewKey",
    "confirmedCount",
    "excludedRecipientMask",
  ],
};

const validName = (value: unknown) =>
  value === null ||
  (typeof value === "string" &&
    !/\p{Cc}/u.test(value) && [...value.trim()].length <= 100);

const importFields = [
  "email",
  "source",
  "consentedAt",
  "firstName",
  "lastName",
  "activityConsentedAt",
  "activityConsentSource",
  "activityConsentVersion",
];

const editFields = [
  "contactId",
  "firstName",
  "lastName",
  "previousFirstName",
  "previousLastName",
];

const validEdit = (row: unknown) =>
  !!row && typeof row === "object" &&
  Object.keys(row).every((key) => editFields.includes(key)) &&
  "contactId" in row && isUUID(row.contactId) &&
  "firstName" in row && validName(row.firstName) &&
  "lastName" in row && validName(row.lastName) &&
  "previousFirstName" in row && validName(row.previousFirstName) &&
  "previousLastName" in row && validName(row.previousLastName);

async function readInput(req: Request) {
  const reader = req.body?.pipeThrough(
    new TextDecoderStream("utf-8", { fatal: true }),
  ).getReader();
  if (!reader) return null;
  let body = "";
  for (;;) {
    const entry = await reader.read();
    if (entry.done) {
      const input = JSON.parse(body);
      return input?.action === "saveContacts" ||
          body.length <= (input?.action === "importContacts" ? 256000 : 56000)
        ? input
        : null;
    }
    body += entry.value;
    if (body.length > 512000) {
      await reader.cancel();
      return null;
    }
  }
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers });
  if (req.method !== "POST") {
    return response(405, { code: "method_not_allowed" });
  }
  const authorization = req.headers.get("Authorization");
  let actor;
  try {
    actor = authorization?.startsWith("Bearer ")
      ? (await getSupabaseUser(authorization))?.user?.id
      : null;
  } catch {
    return response(401, { code: "authentication_required" });
  }
  if (!actor) return response(401, { code: "authentication_required" });
  let input;
  try {
    input = await readInput(req);
  } catch {
    return invalid();
  }
  if (!input || typeof input !== "object" || Array.isArray(input)) {
    return invalid();
  }
  const { action, occasionId, unitId, ...payload } = input;
  const byUnit = Object.hasOwn(input, "unitId");
  const routeId = byUnit ? unitId : occasionId;
  if (
    typeof action !== "string" || !Object.hasOwn(keys, action) ||
    !Number.isSafeInteger(routeId) || routeId <= 0 ||
    byUnit === Object.hasOwn(input, "occasionId") ||
    !Object.keys(payload).every((key) => keys[action].includes(key)) ||
    (keys[action].includes("campaignId") && !isUUID(payload.campaignId)) ||
    (keys[action].includes("requestId") && !isUUID(payload.requestId)) ||
    (keys[action].includes("revision") &&
      (!Number.isSafeInteger(payload.revision) || payload.revision < 0)) ||
    (payload.senderId != null && !isUUID(payload.senderId))
  ) return invalid();
  if (
    (action === "deliveryPage" &&
      (("afterId" in payload && !isUUID(payload.afterId)) ||
        ("limit" in payload && (!Number.isSafeInteger(payload.limit) ||
          payload.limit < 1 || payload.limit > 100)) ||
        ("search" in payload && (typeof payload.search !== "string" ||
          payload.search.length > 254)) ||
        ("state" in payload && (typeof payload.state !== "string" ||
          !/^[a-z_]{1,40}$/.test(payload.state))))) ||
    (action === "deliveryDetail" && !isUUID(payload.recipientId)) ||
    (action === "contacts" &&
      (("offset" in payload &&
        (!Number.isSafeInteger(payload.offset) || payload.offset < 0 ||
          payload.offset > 2147483647)) ||
        ("search" in payload &&
          (typeof payload.search !== "string" ||
            payload.search.length > 254)))) ||
    (keys[action].includes("contactId") && !isUUID(payload.contactId)) ||
    (action === "exportContacts" &&
      (("afterId" in payload || "asOf" in payload) &&
        (!isUUID(payload.afterId) || typeof payload.asOf !== "string" ||
          payload.asOf.length > 40))) ||
    (action === "updateContactNames" &&
      (!validName(payload.firstName) || !validName(payload.lastName))) ||
    ((action === "saveContacts" || "organizerRevision" in payload) &&
      (!Number.isSafeInteger(payload.organizerRevision) ||
        payload.organizerRevision < 0)) ||
    (action === "saveContacts" &&
      (!Array.isArray(payload.updates) || payload.updates.length > 100 ||
        !payload.updates.every(validEdit) ||
        !Array.isArray(payload.removals) || payload.removals.length > 100 ||
        !payload.removals.every(isUUID))) ||
    ((action === "importContacts" || action === "saveContacts") &&
      (!Array.isArray(payload.contacts) || payload.contacts.length > 100 ||
        (action === "importContacts" && payload.contacts.length < 1) ||
        typeof payload.consentConfirmed !== "boolean" ||
        (payload.contacts.length > 0 && !payload.consentConfirmed) ||
        !payload.contacts.every((row: unknown) =>
          !!row && typeof row === "object" &&
          Object.keys(row).every((field) => importFields.includes(field)) &&
          (!("firstName" in row) || validName(row.firstName)) &&
          (!("lastName" in row) || validName(row.lastName)) &&
          "email" in row && typeof row.email === "string" &&
          "source" in row && typeof row.source === "string" &&
          "consentedAt" in row && typeof row.consentedAt === "string"
        )))
  ) return invalid();
  if (
    action === "confirm" && (!Number.isSafeInteger(payload.confirmedCount) ||
      payload.confirmedCount < 1 ||
      ("excludedRecipientMask" in payload &&
        (typeof payload.excludedRecipientMask !== "string" ||
          !/^([0-9a-f]{2})+$/.test(payload.excludedRecipientMask))) ||
      !/^[0-9a-f]{64}$/.test(payload.previewKey ?? ""))
  ) return invalid();
  const command = byUnit ? "newsletter_unit_command" : "newsletter_command";
  const scope = byUnit ? { p_unit: unitId } : { p_occasion: occasionId };
  try {
    if (action === "save") {
      const submitted = payload.draft;
      const draft = normalizeNewsletterDraft(submitted);
      if (
        !draft || typeof payload.title !== "string" ||
        payload.title.length > 160 ||
        ("includeExternal" in payload &&
          typeof payload.includeExternal !== "boolean") ||
        !Array.isArray(payload.formIds) ||
        (payload.formIds.length < 1 && payload.includeExternal !== true) ||
        payload.formIds.length > 30 ||
        !payload.formIds.every((id: unknown) =>
          typeof id === "number" && Number.isSafeInteger(id) && id > 0
        )
      ) return invalid();
      if (payload.revision > 0 && !Object.hasOwn(submitted, "layout")) {
        // The previous composer only sends subject and body. Preserve the
        // design of drafts it edits, using the same scoped revision check.
        const existing = await supabaseAdmin.rpc(command, {
          p_actor: actor,
          ...scope,
          p_action: "get",
          p_input: { campaignId: payload.campaignId },
        });
        if (existing.error && !/^PT(?:403|404)$/.test(existing.error.code)) {
          throw existing.error;
        }
        if (existing.data?.revision === payload.revision) {
          const saved = await openEmail<NewsletterDraft>(existing.data.content);
          draft.layout ??= saved.layout;
          draft.images ??= saved.images;
          draft.action ??= saved.action;
        }
      }
      delete payload.draft;
      payload.content = await sealEmail(draft);
      if (draft.images?.length) {
        payload.imageUrls = draft.images.map((image) => image.url);
      }
      payload.contentHash = await emailPayloadHash(JSON.stringify(draft));
    }
    const { data, error } = await supabaseAdmin.rpc(command, {
      p_actor: actor,
      ...scope,
      p_action: action,
      p_input: payload,
    });
    if (error) {
      const status = /^PT(?:400|403|404|409|422|429)$/.test(error.code)
        ? Number(error.code.slice(2))
        : 500;
      return response(status, {
        code: status === 500 ? "newsletter_command_failed" : error.message,
      });
    }
    if (action === "preview" || action === "get") {
      const { content, context, ...result } = data;
      const draft = await openEmail<NewsletterDraft>(content);
      if (action === "get") return response(200, { ...result, draft });
      const preview = renderNewsletter(draft, context, "", null);
      return response(200, {
        ...result,
        preview: {
          html: preview.html,
          wrapperHtml: context.wrapperHtml,
          imageSources: draft.images?.map((image) => image.url) ?? [],
          text: preview.text,
          subject: preview.subject,
          from: preview.from,
        },
      });
    }
    return response(200, data);
  } catch {
    return response(500, { code: "newsletter_command_failed" });
  }
});
