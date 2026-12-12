import { emailGreeting } from "./emailCommunication.ts";
import { escapeEmailHtml } from "./emailActionLink.ts";
import { substituteEmailSubject } from "./emailTemplateComposition.ts";
import {
  emailVariableContract,
  emailVariablePattern,
} from "./emailVariables.ts";
import { resolveCommunicationTone } from "./communicationTone.ts";
import { type PreparedEmail, renderResolvedEmail } from "./emailDelivery.ts";

const layouts = { classic: 0, featured: 1, gallery: 3 } as const;
type NewsletterLayout = keyof typeof layouts;
type NewsletterImage = { url: string; alt: string };
type NewsletterAction = { label: string; url: string };

export type NewsletterDraft = {
  subject: string;
  body: string;
  layout?: NewsletterLayout;
  images?: NewsletterImage[];
  action?: NewsletterAction;
};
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
  cs: ["Newsletter", "Odhlásit odběr", "Ochrana osobních údajů"],
  sk: ["Newsletter", "Odhlásiť odber", "Ochrana osobných údajov"],
  de: ["Newsletter", "Abmelden", "Datenschutz"],
  es: ["Boletín informativo", "Cancelar suscripción", "Privacidad"],
  pl: ["Newsletter", "Zrezygnuj z subskrypcji", "Prywatność"],
  uk: ["Інформаційна розсилка", "Відписатися", "Конфіденційність"],
  en: ["Newsletter", "Unsubscribe", "Privacy notice"],
};
const controls = /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u;

export function normalizeNewsletterDraft(
  value: unknown,
): NewsletterDraft | null {
  if (!value || typeof value !== "object") return null;
  const { subject, body, layout = "classic", images = [], action } =
    value as Record<string, unknown>;
  if (typeof subject !== "string" || typeof body !== "string") return null;
  const draft: NewsletterDraft = {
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
  if (
    typeof layout !== "string" || !Object.hasOwn(layouts, layout) ||
    !Array.isArray(images) ||
    images.length > layouts[layout as NewsletterLayout]
  ) return null;
  if (layout !== "classic") draft.layout = layout as NewsletterLayout;
  const acceptedImages: NewsletterImage[] = [];
  for (const candidate of images) {
    if (!candidate || typeof candidate !== "object") return null;
    const { url, alt = "" } = candidate as Record<string, unknown>;
    if (
      typeof url !== "string" || url.length > 512 ||
      !/^https:\/\/(?:a\.)?img\.festapp\.net\/images\/[a-zA-Z0-9._/-]+$/.test(
        url,
      ) ||
      url.split("/").some((part) => part === "." || part === "..") ||
      typeof alt !== "string" || !validLabel(alt, 160)
    ) return null;
    acceptedImages.push({ url, alt: alt.trim() });
  }
  if (acceptedImages.length) draft.images = acceptedImages;
  if (action != null) {
    if (typeof action !== "object") return null;
    const { label, url } = action as Record<string, unknown>;
    if (
      typeof label !== "string" || !label.trim() || !validLabel(label, 80) ||
      typeof url !== "string" || !validLabel(url, 2048)
    ) return null;
    const link = URL.parse(url.trim());
    if (!link || link.protocol !== "https:" || link.username || link.password) {
      return null;
    }
    draft.action = { label: label.trim(), url: link.href };
  }
  return draft;
}

function validLabel(text: string, limit: number): boolean {
  return [...text].length <= limit && !controls.test(text) &&
    !/\{\{|\}\}/.test(text);
}

function newsletterImage(image: NewsletterImage, width: number): string {
  return `<img src="${escapeEmailHtml(image.url)}" alt="${
    escapeEmailHtml(image.alt)
  }" width="${width}" style="display:block;width:100%;max-width:${width}px;height:auto;border:0">`;
}

function newsletterLayoutHtml(draft: NewsletterDraft, content: string): string {
  const images = draft.images ?? [];
  const cta = draft.action
    ? `<p style="margin:22px 0"><a href="${
      escapeEmailHtml(draft.action.url)
    }" style="display:inline-block;background-color:#24486b;color:#ffffff;padding:12px 20px;border-radius:6px;font-weight:bold;text-decoration:none">${
      escapeEmailHtml(draft.action.label)
    }</a></p>`
    : "";
  if (draft.layout === "featured" && images[0]) {
    return `<div style="margin:0 0 20px">${
      newsletterImage(images[0], 600)
    }</div>${content}${cta}`;
  }
  if (draft.layout === "gallery" && images.length > 0) {
    const cells = images.map((image) =>
      `<td style="vertical-align:top;padding:4px" width="${
        Math.floor(100 / images.length)
      }%">${newsletterImage(image, Math.floor(600 / images.length))}</td>`
    ).join("");
    return `${content}<table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr>${cells}</tr></table>${cta}`;
  }
  return content + cta;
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
  const [newsletterLabel, unsubscribeLabel, privacy] =
    Object.hasOwn(copy, language) ? copy[language] : copy.en;
  const values = {
    occasionTitle: context.title,
    greeting: emailGreeting(
      resolveCommunicationTone(context.tone),
      context.locale,
    ),
  };
  const paragraphs = draft.body.split(/\n{2,}/).map((part) =>
    `<p>${escapeEmailHtml(part).replace(/\n/g, "<br>")}</p>`
  ).join("");
  const privacyUrls = context.privacyUrls.filter((value) => {
    const url = URL.parse(value);
    return url?.protocol === "https:" && !url.username && !url.password;
  });
  const linkHtml = privacyUrls.map((url) =>
    `<a href="${escapeEmailHtml(url)}">${privacy}</a>`
  ).join(" · ");
  const unsubscribeStyle = 'style="font-weight:600;text-decoration:underline"';
  const unsubscribeHtml = unsubscribe
    ? `<a href="${
      escapeEmailHtml(unsubscribe)
    }" ${unsubscribeStyle}>${unsubscribeLabel}</a>`
    : `<span ${unsubscribeStyle}>${unsubscribeLabel}</span>`;
  const organizer = escapeEmailHtml(context.organizer);
  const contact = escapeEmailHtml(context.replyTo);
  const footer =
    '<div style="border-top:1px solid #d0d5dd;margin-top:24px;padding-top:12px;font-size:13px">' +
    `<p><strong>${organizer}</strong><br><a href="mailto:${contact}">${contact}</a></p>` +
    `<p>${[linkHtml, unsubscribeHtml].filter(Boolean).join(" · ")}</p></div>`;
  const heading =
    `<p style="font-size:13px;font-weight:600">${newsletterLabel}</p>`;
  const text = [
    newsletterLabel,
    substituteEmailSubject(draft.body, values),
    ...(draft.action ? [`${draft.action.label}: ${draft.action.url}`] : []),
    `${context.organizer}\n${context.replyTo}`,
    ...privacyUrls.map((url) => `${privacy}: ${url}`),
    unsubscribe ? `${unsubscribeLabel}: ${unsubscribe}` : unsubscribeLabel,
  ].join("\n\n");
  const prepared = renderResolvedEmail(
    {
      templateCode: "NEWSLETTER",
      substitutions: values,
      from: context.from,
      to: recipient,
      replyTo: context.replyTo,
    },
    {
      template: {
        id: null,
        subject: draft.subject,
        html: heading + newsletterLayoutHtml(draft, paragraphs),
      },
      wrapper: { html: context.wrapperHtml },
    },
    footer,
  );
  const expanded = prepared.subject.replace(
    /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/gu,
    " ",
  );
  return {
    ...prepared,
    subject: `${test ? "[TEST] " : ""}${[...expanded].slice(0, 160).join("")}`,
    text,
    newsletter: {
      unsubscribe,
      test,
      customSender: context.customSender === true,
      senderChallenge: context.senderChallenge ?? null,
    },
  };
}
