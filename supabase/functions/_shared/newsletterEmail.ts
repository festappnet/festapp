import { completeEmailContent } from "./emailContentCompletion.ts";
import { emailGreeting } from "./emailCommunication.ts";
import { escapeEmailHtml } from "./emailActionLink.ts";
import {
  substituteEmailHtml,
  substituteEmailSubject,
} from "./emailTemplateComposition.ts";
import { styleEmailPlainValues } from "./emailPlainValueStyles.ts";
import {
  assertCanonicalEmailTemplate,
  emailVariableContract,
  emailVariablePattern,
} from "./emailVariables.ts";
import { resolveCommunicationTone } from "./communicationTone.ts";
import type { PreparedEmail } from "./emailDelivery.ts";

export type NewsletterDraft = { subject: string; body: string };
export type NewsletterContext = {
  title: string;
  locale: string;
  organizer: string;
  replyTo: string;
  from: string;
  tone: string;
  wrapperHtml: string | null;
  privacyUrls: string[];
  customSender?: boolean;
  senderChallenge?: string | null;
};

const copy: Record<string, [string, string, string]> = {
  cs: ["Obchodní sdělení", "Odhlásit odběr", "Ochrana osobních údajů"],
  sk: ["Obchodné oznámenie", "Odhlásiť odber", "Ochrana osobných údajov"],
  de: ["Werbliche Nachricht", "Abmelden", "Datenschutz"],
  es: ["Comunicación comercial", "Cancelar suscripción", "Privacidad"],
  pl: ["Informacja handlowa", "Zrezygnuj z subskrypcji", "Prywatność"],
  uk: ["Комерційне повідомлення", "Відписатися", "Конфіденційність"],
  en: ["Marketing email", "Unsubscribe", "Privacy notice"],
};
const controls = /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u;

export function normalizeNewsletterDraft(
  value: unknown,
): NewsletterDraft | null {
  if (!value || typeof value !== "object") return null;
  const { subject, body } = value as Record<string, unknown>;
  if (typeof subject !== "string" || typeof body !== "string") return null;
  const draft = {
    subject: subject.normalize("NFC").trim(),
    body: body.replace(/\r\n?/g, "\n").normalize("NFC").trim(),
  };
  if (
    !draft.subject || [...draft.subject].length > 160 || !draft.body ||
    new TextEncoder().encode(draft.body).length > 24000 ||
    controls.test(draft.subject) ||
    controls.test(draft.body.replace(/\n/g, ""))
  ) return null;
  for (const part of [draft.subject, draft.body]) {
    const literal = part.replace(
      emailVariablePattern,
      (token, code) =>
        (emailVariableContract.templates.NEWSLETTER as readonly string[])
            .includes(code)
          ? ""
          : token,
    );
    if (/\{\{|\}\}/.test(literal)) return null;
  }
  return draft;
}

export function newsletterUnsubscribeUrl(
  token: string,
  locale: string,
): string {
  if (!/^[0-9a-f]{64}$/.test(token)) {
    throw new Error("newsletter_invalid_token");
  }
  const url = new URL(Deno.env.get("NEWSLETTER_UNSUBSCRIBE_URL") ?? "");
  if (
    url.protocol !== "https:" || url.username || url.password || url.search ||
    url.hash ||
    !url.pathname.endsWith("/newsletter-unsubscribe")
  ) throw new Error("newsletter_unsubscribe_url_invalid");
  url.searchParams.set("token", token);
  const language = locale.toLowerCase().split(/[-_]/)[0];
  if (Object.hasOwn(copy, language)) url.searchParams.set("lang", language);
  return url.href;
}

export function renderNewsletter(
  draft: NewsletterDraft,
  context: NewsletterContext,
  recipient: string,
  unsubscribe: string | null,
  test = false,
): PreparedEmail {
  const language = context.locale.toLowerCase().split(/[-_]/)[0];
  const [marketing, unsubscribeLabel, privacy] = Object.hasOwn(copy, language)
    ? copy[language]
    : copy.en;
  assertCanonicalEmailTemplate(context.wrapperHtml);
  const values = {
    occasionTitle: context.title,
    greeting: emailGreeting(
      resolveCommunicationTone(context.tone),
      context.locale,
    ),
  };
  const expanded = substituteEmailSubject(draft.subject, values).replace(
    /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/gu,
    " ",
  );
  const subject = `${test ? "[TEST] " : ""}${
    [...expanded].slice(0, 160).join("")
  }`;
  const paragraphs = draft.body.split(/\n{2,}/).map((part) =>
    `<p>${
      substituteEmailHtml(escapeEmailHtml(part), values).replace(/\n/g, "<br>")
    }</p>`
  ).join("");
  const privacyUrls = context.privacyUrls.filter((value) => {
    const url = URL.parse(value);
    return url?.protocol === "https:" && !url.username && !url.password;
  });
  const linkHtml = privacyUrls.map((url) =>
    `<a href="${escapeEmailHtml(url)}">${privacy}</a>`
  ).join(" · ");
  const unsubscribeHtml = unsubscribe
    ? `<a href="${escapeEmailHtml(unsubscribe)}">${unsubscribeLabel}</a>`
    : `<span>${unsubscribeLabel}</span>`;
  const footer =
    `<p>${marketing} · ${escapeEmailHtml(context.organizer)}<br>${
      escapeEmailHtml(context.replyTo)
    }</p>` +
    `<p>${[linkHtml, unsubscribeHtml].filter(Boolean).join(" · ")}</p>`;
  const text = [
    substituteEmailSubject(draft.body, values),
    `${marketing} · ${context.organizer}\n${context.replyTo}`,
    ...privacyUrls.map((url) => `${privacy}: ${url}`),
    unsubscribe ? `${unsubscribeLabel}: ${unsubscribe}` : unsubscribeLabel,
  ].join("\n\n");
  return {
    from: context.from,
    to: recipient,
    replyTo: context.replyTo,
    subject,
    text,
    html: styleEmailPlainValues(
      completeEmailContent(
        paragraphs + footer,
        [],
        context.wrapperHtml?.includes("{{content}}")
          ? context.wrapperHtml
          : null,
      ),
    ),
    attachments: [],
    newsletter: {
      unsubscribe,
      test,
      customSender: context.customSender === true,
      senderChallenge: context.senderChallenge ?? null,
    },
  };
}
