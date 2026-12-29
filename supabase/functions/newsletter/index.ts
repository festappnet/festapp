import { getSupabaseUser, supabaseAdmin } from "../_shared/supabaseUtil.ts";
import {
  emailPayloadHash,
  openEmail,
  sealEmail,
} from "../_shared/emailPayload.ts";
import {
  type NewsletterContext,
  type NewsletterDraft,
  normalizeNewsletterDraft,
  renderNewsletter,
  renderNewsletterTemplatePreviews,
} from "../_shared/newsletterEmail.ts";
import { normalizeCompositionPalette } from "../_shared/emailCompositionBlocks.ts";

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
  contacts: ["offset", "search", "formId"],
  history: ["afterId", "search"],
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
  deleteDraft: ["campaignId", "revision"],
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
  renderDraft: ["campaignId", "senderId", "formIds", "draft", "choicePalette"],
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

function renderPreview(draft: NewsletterDraft, context: NewsletterContext) {
  const preview = renderNewsletter(draft, context, "", null);
  return {
    html: preview.html,
    wrapperHtml: context.wrapperHtml,
    imageSources: draft.images?.map((image) => image.url) ?? [],
    text: preview.text,
    subject: preview.subject,
    from: preview.from,
    replyTo: preview.replyTo,
  };
}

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
  const { action, occasionId, unitId, workspace, ...payload } = input;
  const byUnit = Object.hasOwn(input, "unitId");
  const routeId = byUnit ? unitId : occasionId;
  if (
    typeof action !== "string" || !Object.hasOwn(keys, action) ||
    !Number.isSafeInteger(routeId) || routeId <= 0 ||
    byUnit === Object.hasOwn(input, "occasionId") ||
    (Object.hasOwn(input, "workspace") && workspace !== "mail") ||
    !Object.keys(payload).every((key) => keys[action].includes(key)) ||
    (keys[action].includes("campaignId") && !isUUID(payload.campaignId)) ||
    (keys[action].includes("requestId") && !isUUID(payload.requestId)) ||
    (keys[action].includes("revision") &&
      (!Number.isSafeInteger(payload.revision) || payload.revision < 0)) ||
    (payload.senderId != null && !isUUID(payload.senderId))
  ) return invalid();
  if (
    (action === "deleteDraft" && (payload.revision < 1 || payload.revision > 2147483647)) ||
    (action === "deliveryPage" &&
      (("afterId" in payload && !isUUID(payload.afterId)) ||
        ("limit" in payload && (!Number.isSafeInteger(payload.limit) ||
          payload.limit < 1 || payload.limit > 100)) ||
        ("search" in payload && (typeof payload.search !== "string" ||
          payload.search.length > 254)) ||
        ("state" in payload && (typeof payload.state !== "string" ||
          !/^[a-z_]{1,40}$/.test(payload.state))))) ||
    (action === "deliveryDetail" && !isUUID(payload.recipientId)) ||
    (action === "history" &&
      (("afterId" in payload && !isUUID(payload.afterId)) ||
        ("search" in payload && (typeof payload.search !== "string" ||
          payload.search.length > 254)))) ||
    (action === "contacts" &&
      (("formId" in payload &&
        (!Number.isSafeInteger(payload.formId) || payload.formId <= 0)) ||
        ("offset" in payload &&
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
  if (workspace === "mail") payload.workspace = workspace;
  const command = byUnit ? "newsletter_unit_command" : "newsletter_command";
  const scope = byUnit ? { p_unit: unitId } : { p_occasion: occasionId };
  try {
    let liveDraft: NewsletterDraft | null = null;
    const choicePalette = normalizeCompositionPalette(payload.choicePalette);
    if (action === "renderDraft") {
      liveDraft = normalizeNewsletterDraft(payload.draft, true);
      if (
        !liveDraft ||
        (Object.hasOwn(payload, "choicePalette") && !choicePalette) ||
        !Array.isArray(payload.formIds) ||
        payload.formIds.length > 30 ||
        !payload.formIds.every((id: unknown) =>
          typeof id === "number" && Number.isSafeInteger(id) && id > 0
        ) ||
        (liveDraft.composition && liveDraft.action &&
          liveDraft.composition.occasionId === undefined)
      ) return invalid();
      delete payload.draft;
      delete payload.choicePalette;
      if (liveDraft.images?.length) {
        payload.imageUrls = liveDraft.images.map((image) => image.url);
      }
      if (liveDraft.composition) {
        payload.compositionKind = liveDraft.composition.kind;
        if (liveDraft.action) {
          payload.compositionTarget = {
            kind: liveDraft.composition.kind,
            occasionId: liveDraft.composition.occasionId,
            url: liveDraft.action.url,
          };
        }
      }
    }
    // Only the server can unseal a saved target. SQL rechecks its ownership
    // and public link under the campaign revision before recording a new run.
    let saved: NewsletterDraft | undefined;
    if (
      ["save", "preview", "test", "confirm"].includes(action) &&
      payload.revision > 0
    ) {
      const existing = await supabaseAdmin.rpc(command, {
        p_actor: actor,
        ...scope,
        p_action: "get",
        p_input: { campaignId: payload.campaignId, workspace },
      });
      if (existing.error) {
        if (/^PT(?:403|404)$/.test(existing.error.code)) {
          return response(Number(existing.error.code.slice(2)), {
            code: existing.error.message,
          });
        }
        throw existing.error;
      }
      if (existing.data.state === "draft") {
        if (
          existing.data.revision !== payload.revision || !existing.data.content
        ) {
          return response(409, { code: "newsletter_stale_draft" });
        }
        saved = await openEmail<NewsletterDraft>(existing.data.content);
      }
    }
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
      if (saved?.composition && !draft.composition) {
        return response(409, { code: "newsletter_composition_required" });
      }
      if (saved && !draft.document && !draft.composition && !Object.hasOwn(submitted, "layout")) {
        draft.layout ??= saved.layout;
        draft.images ??= saved.images;
        draft.action ??= saved.action;
      }
      if (saved?.edition && !draft.document && !Object.hasOwn(submitted, "edition") && !draft.composition) {
        draft.edition = saved.edition;
      }
      saved = draft;
      delete payload.draft;
      payload.content = await sealEmail(draft);
      if (draft.images?.length) {
        payload.imageUrls = draft.images.map((image) => image.url);
      }
      payload.contentHash = await emailPayloadHash(JSON.stringify(draft));
    }
    if (saved?.composition) {
      payload.compositionTarget = {
        kind: saved.composition.kind,
        occasionId: saved.composition.occasionId,
        url: saved.action?.url ?? null,
      };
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
      if (
        action === "test" && error.details &&
        ((status === 403 &&
          error.message === "newsletter_test_address_unverified") ||
          (status === 429 &&
            ["newsletter_test_limit", "newsletter_send_budget"].includes(
              error.message,
            )))
      ) {
        const { status: availability, limit, remaining, retryAt } = JSON.parse(
          error.details,
        );
        return response(status, {
          code: error.message,
          testAvailability: { status: availability, limit, remaining, retryAt },
        });
      }
      return response(status, {
        code: status === 500 ? "newsletter_command_failed" : error.message,
      });
    }
    if (action === "preview" || action === "get") {
      const { content, context, ...result } = data;
      const draft = await openEmail<NewsletterDraft>(content);
      if (action === "get") return response(200, { ...result, draft });
      return response(200, {
        ...result,
        preview: renderPreview(draft, context),
      });
    }
    if (liveDraft) {
      return response(200, {
        preview: renderPreview(liveDraft, data.context),
        ...(data.compositionEnabled && !liveDraft.document
          ? {
            templatePreviews: renderNewsletterTemplatePreviews(
              liveDraft,
              data.context,
              choicePalette ?? undefined,
            ),
          }
          : {}),
      });
    }
    return response(200, data);
  } catch {
    return response(500, { code: "newsletter_command_failed" });
  }
});
