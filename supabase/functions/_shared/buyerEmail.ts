import { completeEmailContent } from "./emailContentCompletion.ts";
import { styleEmailPlainValues } from "./emailPlainValueStyles.ts";
import { escapeEmailHtml } from "./emailActionLink.ts";
import { emailGreeting } from "./emailCommunication.ts";
import { resolveCommunicationTone } from "./communicationTone.ts";
import {
  substituteEmailHtml,
  substituteEmailSubject,
} from "./emailTemplateComposition.ts";
import {
  assertCanonicalEmailTemplate,
  emailVariableContract,
  emailVariablePattern,
} from "./emailVariables.ts";

export type BuyerDraft = { subject: string; body: string };
export type BuyerEmailContext = {
  title: string;
  locale: string;
  replyTo: string;
  tone: string;
  wrapperHtml?: string | null;
  bannerUrl?: string | null;
};

const prohibitedContent =
  /(?:[a-z][a-z0-9+.-]*:\/\/|\b(?:https?|ftp|mailto|tel|data):|\b(?:[0-9]{1,3}\.){3}[0-9]{1,3}\b|\bwww\.|[\p{L}\p{N}-]+(?:\.[\p{L}\p{N}-]+)*\.[\p{L}]{2,}(?=\b|[\s\p{P}]|$)|\{\{|\}\}|\$\{)/iu;
const controls = /[\p{Cc}\p{Cf}]/u;

function supportedBuyerContent(text: string): boolean {
  const withoutVariables = text.replace(
    emailVariablePattern,
    (token, code) =>
      (emailVariableContract.templates.BUYER_NOTICE as readonly string[])
          .includes(code)
        ? " "
        : token,
  );
  return !prohibitedContent.test(withoutVariables);
}

export function normalizeBuyerDraft(value: unknown): BuyerDraft | null {
  if (!value || typeof value !== "object") return null;
  const { subject, body } = value as Partial<BuyerDraft>;
  if (
    typeof subject !== "string" || typeof body !== "string" ||
    controls.test(subject)
  ) return null;
  const draft = {
    subject: subject.normalize("NFC").trim(),
    body: body.replace(/\r\n?/g, "\n").normalize("NFC").trim(),
  };
  if (
    !draft.subject || [...draft.subject].length > 160 || !draft.body ||
    new TextEncoder().encode(draft.body).length > 8000 ||
    controls.test(draft.body.replace(/\n/g, "")) ||
    !supportedBuyerContent(draft.subject) || !supportedBuyerContent(draft.body)
  ) return null;
  return draft;
}

const copy: Record<string, { event: string; test: string }> = {
  cs: { event: "Zpráva pořadatele akce", test: "TEST" },
  sk: { event: "Správa organizátora podujatia", test: "TEST" },
  en: { event: "Message from the event organizer", test: "TEST" },
  de: { event: "Nachricht des Veranstalters", test: "TEST" },
  pl: { event: "Wiadomość od organizatora wydarzenia", test: "TEST" },
  uk: { event: "Повідомлення від організатора події", test: "ТЕСТ" },
};

export function renderBuyerEmail(
  draft: BuyerDraft,
  context: BuyerEmailContext,
  test = false,
) {
  const language = context.locale.toLowerCase().split(/[-_]/)[0];
  const labels = Object.hasOwn(copy, language) ? copy[language] : copy.en;
  if (
    !/^[^\s<>@,;]+@[^\s<>@,;]+\.[^\s<>@,;]+$/u.test(context.replyTo) ||
    controls.test(context.replyTo)
  ) {
    throw new Error("buyer_email_invalid_reply_to");
  }
  assertCanonicalEmailTemplate(context.wrapperHtml);
  const heading = `${labels.event} ${context.title}`;
  const values = {
    greeting: emailGreeting(
      resolveCommunicationTone(context.tone),
      context.locale,
    ),
    occasionTitle: context.title,
  };
  const expandedSubject = substituteEmailSubject(draft.subject, values)
    .replace(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/gu, " ");
  const subject = [...expandedSubject].slice(0, 160).join("");
  const paragraphs = draft.body.split(/\n{2,}/);
  const html = paragraphs.map((paragraph) =>
    `<p>${
      substituteEmailHtml(escapeEmailHtml(paragraph), values).replace(
        /\n/g,
        "<br>",
      )
    }</p>`
  ).join("");
  return {
    subject: test ? `[${labels.test}] ${subject}` : subject,
    heading,
    replyTo: context.replyTo,
    body: substituteEmailSubject(paragraphs.join("\n\n"), values),
    bannerUrl: context.bannerUrl ?? null,
    html: styleEmailPlainValues(completeEmailContent(
      `<h2>${escapeEmailHtml(heading)}</h2>` + html,
      [],
      context.wrapperHtml,
    )),
  };
}
