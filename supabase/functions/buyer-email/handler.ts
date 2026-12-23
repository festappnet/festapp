import { AuthError } from "../_shared/authError.ts";
import {
  type BuyerEmailContext,
  normalizeBuyerDraft,
  renderBuyerEmail,
} from "../_shared/buyerEmail.ts";

type SentMessage = {
  from: string;
  replyTo?: string;
  subject: string;
  html: string;
  text?: string;
};

type Dependencies = {
  from?: string;
  actor: (authorization: string) => Promise<string | undefined>;
  command: (
    args: Record<string, unknown>,
  ) => Promise<
    {
      data: unknown;
      error: { code: string; message: string; details?: string } | null;
    }
  >;
  hash: (text: string) => Promise<string>;
  seal: (value: unknown) => Promise<unknown>;
  open: (value: Record<string, string>) => Promise<SentMessage>;
};

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Cache-Control": "no-store",
};
const uuid = (value: unknown) =>
  typeof value === "string" &&
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(value);
const respond = (status: number, body: unknown) =>
  Response.json(body, { status, headers: cors });
const invalid = () => respond(400, { code: "buyer_email_invalid_input" });
const permitted: Record<string, string[]> = {
  catalog: [],
  preview: ["draft", "includeWaitlist"],
  send: [
    "draft",
    "requestId",
    "previewId",
    "operational",
    "confirmedCount",
    "excludedRecipientIds",
  ],
  test: ["draft", "requestId"],
  status: ["requestId", "batchId"],
  history: ["before"],
  detail: ["batchId"],
};

export function buyerEmailHandler(deps: Dependencies) {
  return async (req: Request): Promise<Response> => {
    if (req.method === "OPTIONS") {
      return new Response("ok", { headers: cors });
    }
    if (req.method !== "POST") {
      return respond(405, { code: "method_not_allowed" });
    }
    try {
      const authorization = req.headers.get("Authorization");
      let actor;
      try {
        actor = authorization?.startsWith("Bearer ")
          ? await deps.actor(authorization)
          : undefined;
      } catch (error) {
        const status = error instanceof AuthError ? error.status : 401;
        return respond(status, {
          code: status === 401
            ? "authentication_required"
            : "buyer_email_forbidden",
        });
      }
      if (!actor) return respond(401, { code: "authentication_required" });
      let input;
      try {
        const reader = req.body?.pipeThrough(
          new TextDecoderStream("utf-8", { fatal: true }),
        ).getReader();
        if (!reader) return invalid();
        let body = "";
        for (;;) {
          const chunk = await reader.read();
          if (chunk.done) break;
          body += chunk.value;
          if (body.length > 52000) {
            await reader.cancel();
            return invalid();
          }
        }
        input = JSON.parse(body);
      } catch {
        return invalid();
      }
      if (!input || typeof input !== "object" || Array.isArray(input)) {
        return invalid();
      }
      const { action, occasionId, ...args } = input;
      if (
        typeof action !== "string" || !Object.hasOwn(permitted, action) ||
        !Number.isSafeInteger(occasionId) || occasionId < 1 ||
        Object.keys(args).some((key) => !permitted[action].includes(key))
      ) return invalid();
      if (
        "includeWaitlist" in args && typeof args.includeWaitlist !== "boolean"
      ) return invalid();
      const parameters = { ...args };
      let draft = null;
      if (action === "preview" || action === "test" || action === "send") {
        draft = normalizeBuyerDraft(args.draft);
        if (
          !draft ||
          Object.keys(args.draft).some((key) =>
            key !== "subject" && key !== "body" && key !== "bodyFormat" &&
            key !== "composition"
          )
        ) return invalid();
        delete parameters.draft;
        if (draft.composition) {
          parameters.compositionKind = draft.composition.kind;
        }
        parameters.contentHash = await deps.hash(JSON.stringify(draft));
      }
      if ((action === "send" || action === "test") && !uuid(args.requestId)) {
        return invalid();
      }
      if (
        action === "send" &&
        (!uuid(args.previewId) || args.operational !== true ||
          !Number.isInteger(args.confirmedCount) ||
          args.confirmedCount < 1 || args.confirmedCount > 500)
      ) return invalid();
      if (action === "send" && args.excludedRecipientIds !== undefined) {
        const ids = args.excludedRecipientIds;
        if (
          !Array.isArray(ids) || ids.length > 500 ||
          ids.some((id) =>
            typeof id !== "string" || !/^[a-f0-9]{64}$/.test(id)
          ) ||
          new Set(ids).size !== ids.length
        ) return invalid();
      }
      if (
        action === "status" &&
        (Object.keys(args).length !== 1 ||
          !uuid(args.requestId ?? args.batchId))
      ) return invalid();
      if (
        action === "history" && args.before !== undefined && !uuid(args.before)
      ) return invalid();
      if (action === "detail" && !uuid(args.batchId)) return invalid();
      if (action === "send" || action === "test") {
        parameters.content = await deps.seal(draft);
      }

      const { data, error } = await deps.command({
        p_actor: actor,
        p_occasion: occasionId,
        p_action: action,
        p_input: parameters,
      });
      if (error) {
        const status = /^PT(?:400|403|404|409|429)$/.test(error.code)
          ? Number(error.code.slice(2))
          : 500;
        const code = /^buyer_email_[a-z_]+$/.test(error.message)
          ? error.message
          : status === 429
          ? "buyer_email_budget"
          : "buyer_email_error";
        let retryAfterSeconds;
        if (status === 429 && error.details) {
          try {
            const retry = JSON.parse(error.details).retryAfterSeconds;
            if (Number.isSafeInteger(retry) && retry > 0) {
              retryAfterSeconds = retry;
            }
          } catch { /* Optional quota metadata. */ }
        }
        return respond(status, { code, retryAfterSeconds });
      }
      if (action === "preview" && draft) {
        if (
          (data as Record<string, unknown> | null)?.error ===
            "buyer_email_audience_limit"
        ) {
          return respond(429, { code: "buyer_email_audience_limit" });
        }
        const {
          title,
          locale,
          replyTo,
          tone,
          wrapperHtml,
          bannerUrl,
          ...counts
        } = data as
          & BuyerEmailContext
          & Record<string, unknown>;
        return respond(200, {
          ...counts,
          preview: {
            ...(deps.from ? { from: deps.from } : {}),
            ...renderBuyerEmail(draft, {
              title,
              locale,
              replyTo,
              tone,
              wrapperHtml,
              bannerUrl,
            }),
          },
        });
      }
      if (action === "detail") {
        const { snapshot, ...detail } = data as Record<string, unknown> & {
          snapshot: {
            content: Record<string, string>;
            bannerUrl: string | null;
          } | null;
        };
        let message = null;
        if (snapshot) {
          try {
            const { from, replyTo, subject, html, text } = await deps.open(
              snapshot.content,
            );
            message = {
              from,
              replyTo,
              subject,
              html,
              text,
              bannerUrl: snapshot.bannerUrl,
            };
          } catch {
            // Keep delivery outcomes readable if the historic payload is unavailable.
          }
        }
        return respond(200, { ...detail, message });
      }
      return respond(200, data);
    } catch {
      return respond(500, { code: "buyer_email_error" });
    }
  };
}
