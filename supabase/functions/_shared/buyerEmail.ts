import {
  compositionDocument,
  emailBrandProfile,
  type EmailComposition,
  normalizeComposition,
  renderComposition,
} from "./emailCompositionBlocks.ts";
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

// Older clients and queued drafts omit the format and keep their original heading.
export type BuyerDraft = {
  subject: string;
  body: string;
  bodyFormat?: "template";
  composition?: EmailComposition;
};
const headingToken = "{{buyerNoticeHeading}}";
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

function supportedBuyerContent(text: string, template: boolean): boolean {
  const withoutVariables = text.replace(
    emailVariablePattern,
    (token, code) =>
      (emailVariableContract.templates.BUYER_NOTICE as readonly string[])
          .includes(code) && (template || code !== "buyerNoticeHeading")
        ? " "
        : token,
  );
  return !prohibitedContent.test(withoutVariables);
}

export function normalizeBuyerDraft(value: unknown): BuyerDraft | null {
  if (!value || typeof value !== "object") return null;
  const { subject, body, bodyFormat } = value as Record<string, unknown>;
  if (
    typeof subject !== "string" || typeof body !== "string" ||
    (bodyFormat !== undefined && bodyFormat !== "template") ||
    controls.test(subject)
  ) return null;
  const draft: BuyerDraft = {
    subject: subject.normalize("NFC").trim(),
    body: body.replace(/\r\n?/g, "\n").normalize("NFC").trim(),
    ...(bodyFormat === "template" ? { bodyFormat } : {}),
  };
  if (
    !draft.subject || [...draft.subject].length > 160 || !draft.body ||
    new TextEncoder().encode(draft.body).length > 8000 ||
    controls.test(draft.body.replace(/\n/g, "")) ||
    (bodyFormat === "template" &&
      !draft.body.replaceAll(headingToken, "").trim()) ||
    !supportedBuyerContent(draft.subject, bodyFormat === "template") ||
    !supportedBuyerContent(draft.body, bodyFormat === "template")
  ) return null;
  if (Object.hasOwn(value, "composition")) {
    const composition = normalizeComposition(
      (value as Record<string, unknown>).composition,
      "buyer_notice",
      draft,
      (text) => supportedBuyerContent(text, false),
    );
    if (!composition || bodyFormat !== "template") return null;
    draft.composition = composition;
  }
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

const contactAction: Record<string, string> = {
  cs: "Napsat pořadateli",
  sk: "Napísať organizátorovi",
  en: "Email the organizer",
  de: "Veranstalter kontaktieren",
  es: "Escribir al organizador",
  pl: "Napisz do organizatora",
  uk: "Написати організатору",
};

export function buyerNoticeSender() {
  return `Festapp <${Deno.env.get("DEFAULT_EMAIL") ?? ""}>`;
}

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
  const template = draft.bodyFormat === "template";
  const values = {
    greeting: emailGreeting(
      resolveCommunicationTone(context.tone),
      context.locale,
    ),
    occasionTitle: context.title,
    buyerNoticeHeading: heading,
  };
  const expandedSubject = substituteEmailSubject(draft.subject, values)
    .replace(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/gu, " ");
  const subject = [...expandedSubject].slice(0, 160).join("");
  if (draft.composition) {
    const profile = emailBrandProfile(context, draft.composition);
    const contactLabel = Object.hasOwn(contactAction, language)
      ? contactAction[language]
      : contactAction.en;
    const blocks = renderComposition(
      draft.composition,
      draft.body,
      values.greeting,
      profile,
      {
        contact: context.replyTo,
        action: {
          label: contactLabel,
          url: `mailto:${context.replyTo}`,
        },
      },
    );
    return {
      subject: test ? `[${labels.test}] ${subject}` : subject,
      heading: draft.composition.heading,
      replyTo: context.replyTo,
      body: draft.body,
      text: `${blocks.text}\n\n${contactLabel}: ${context.replyTo}`,
      bannerUrl: context.bannerUrl ?? null,
      html: styleEmailPlainValues(compositionDocument(
        completeEmailContent(
          blocks.preheader + blocks.html + blocks.footer,
          [],
          profile.wrapperHtml,
        ),
        draft.composition,
      )),
    };
  }
  const headingHtml = `<h2>${escapeEmailHtml(heading)}</h2>`;
  const paragraphs = template
    ? draft.body.split(/\n{2,}|(^[ \t]*\{\{buyerNoticeHeading\}\}[ \t]*$)/m)
      .map((part) => part?.trim()).filter((part): part is string => !!part)
    : draft.body.split(/\n{2,}/);
  const html = paragraphs.map((paragraph) => {
    if (paragraph === headingToken) return headingHtml;
    return `<p>${
      substituteEmailHtml(escapeEmailHtml(paragraph), values).replace(
        /\n/g,
        "<br>",
      )
    }</p>`;
  }).join("");
  return {
    subject: test ? `[${labels.test}] ${subject}` : subject,
    heading: !template || draft.body.includes(headingToken) ? heading : null,
    replyTo: context.replyTo,
    body: substituteEmailSubject(paragraphs.join("\n\n"), values),
    bannerUrl: context.bannerUrl ?? null,
    html: styleEmailPlainValues(completeEmailContent(
      (template ? "" : headingHtml) + html,
      [],
      context.wrapperHtml,
    )),
  };
}
