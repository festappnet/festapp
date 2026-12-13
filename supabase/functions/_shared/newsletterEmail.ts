import { emailGreeting } from "./emailCommunication.ts";
import { escapeEmailHtml } from "./emailActionLink.ts";
import { usableEmailWrapper } from "./emailContentCompletion.ts";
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
  trackAction?: boolean;
  activityAllowed?: boolean;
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

const colorVariants = {
  canvas: [
    "background-color:#ffffff;color:#202124",
    "background-color:#15171b;color:#f2f4f8",
  ],
  classic: [
    "color:#24486b;background-color:#edf3fa;border-left-color:#24486b",
    "color:#d3e6f9;background-color:#243547;border-left-color:#91bde6",
  ],
  featured: [
    "color:#ffffff;background-color:#40336d",
    "color:#f3ecff;background-color:#463776",
  ],
  gallery: [
    "color:#24614b;background-color:#ecf6f0;border-bottom-color:#24614b",
    "color:#c7efde;background-color:#213d33;border-bottom-color:#8ad0b4",
  ],
  classicAction: [
    "background-color:#24486b;color:#ffffff",
    "background-color:#a1c8ee;color:#142637",
  ],
  featuredAction: [
    "background-color:#40336d;color:#ffffff",
    "background-color:#c5b6f9;color:#241943",
  ],
  galleryAction: [
    "background-color:#24614b;color:#ffffff",
    "background-color:#9cdbc0;color:#142d23",
  ],
  link: ["color:#1a4c86", "color:#a1c8ee"],
  divider: ["border-top-color:#d0d5dd", "border-top-color:#555d69"],
} as const;

function colorAttributes(variant: keyof typeof colorVariants, style = "") {
  const [light, dark] = colorVariants[variant];
  return `class="festapp-newsletter-${variant}" style="${style}${light}" data-festapp-dark-style="${dark}"`;
}

const darkRules = Object.entries(colorVariants).map(([variant, [, dark]]) =>
  `.festapp-newsletter-${variant}{${
    dark.split(";").join("!important;")
  }!important;}`
).join("");
const themeHead =
  '<meta name="color-scheme" content="light dark"><meta name="supported-color-schemes" content="light dark">' +
  `<style>:root{color-scheme:light dark;}@media (prefers-color-scheme: dark){${darkRules}}</style>`;

function withNewsletterColorScheme(html: string): string {
  // A custom wrapper may already own the HTML document.
  if (/<\/head\s*>/i.test(html)) {
    return html.replace(/<\/head\s*>/i, (end) => themeHead + end);
  }
  if (/<html(?:\s[^>]*)?>/i.test(html)) {
    return html.replace(
      /<html(?:\s[^>]*)?>/i,
      (start) => `${start}<head>${themeHead}</head>`,
    );
  }
  return `<!doctype html><html><head>${themeHead}</head><body ${
    colorAttributes("canvas", "margin:0;")
  }>${html}</body></html>`;
}

function newsletterLayoutHtml(
  draft: NewsletterDraft,
  label: string,
  content: string,
  trackAction: boolean,
): string {
  const images = draft.images ?? [];
  const layout = draft.layout ?? "classic";
  const headingBorder = {
    classic: "border-left:4px solid;",
    featured: "",
    gallery: "border-bottom:2px solid;",
  }[layout];
  const heading = `<p ${
    colorAttributes(
      layout,
      `margin:0 0 16px;padding:8px 12px;font-size:13px;font-weight:600;${headingBorder}`,
    )
  }>${label}</p>`;
  const cta = draft.action
    ? `<p style="margin:16px 0 4px"><a${
      trackAction ? "" : " ses:no-track"
    } href="${escapeEmailHtml(draft.action.url)}" ${
      colorAttributes(
        `${layout}Action`,
        "display:inline-block;padding:12px 20px;border-radius:6px;font-weight:bold;text-decoration:none;",
      )
    }>${escapeEmailHtml(draft.action.label)}</a></p>`
    : "";
  const lead = layout === "featured" && images[0]
    ? `<div style="margin:0 0 16px">${newsletterImage(images[0], 600)}</div>`
    : "";
  const cells = layout === "gallery" && images.length > 0
    ? images.map((image) =>
      `<td style="vertical-align:top;padding:4px" width="${
        Math.floor(100 / images.length)
      }%">${newsletterImage(image, Math.floor(600 / images.length))}</td>`
    ).join("")
    : "";
  const gallery = cells
    ? `<table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr>${cells}</tr></table>`
    : "";
  return `<div style="padding-top:8px">${heading}${lead}${content}${gallery}${cta}</div>`;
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
    `<p style="margin:0 0 12px;line-height:1.55">${
      escapeEmailHtml(part).replace(/\n/g, "<br>")
    }</p>`
  ).join("");
  const privacyUrls = context.privacyUrls.filter((value) => {
    const url = URL.parse(value);
    return url?.protocol === "https:" && !url.username && !url.password;
  });
  const linkHtml = privacyUrls.map((url) =>
    `<a ses:no-track href="${escapeEmailHtml(url)}" ${
      colorAttributes("link")
    }>${privacy}</a>`
  ).join(" · ");
  const unsubscribeStyle = colorAttributes(
    "link",
    "font-weight:600;text-decoration:underline;",
  );
  const unsubscribeHtml = unsubscribe
    ? `<a ses:no-track href="${
      escapeEmailHtml(unsubscribe)
    }" ${unsubscribeStyle}>${unsubscribeLabel}</a>`
    : `<span ${unsubscribeStyle}>${unsubscribeLabel}</span>`;
  const activityUrl = context.activityAllowed && unsubscribe
    ? new URL(unsubscribe)
    : null;
  activityUrl?.searchParams.set("scope", "activity");
  const activityLabel = ({
    en: "Disable activity tracking",
    cs: "Vypnout měření aktivity",
    sk: "Vypnúť meranie aktivity",
    de: "Aktivitätsmessung deaktivieren",
    es: "Desactivar el seguimiento de actividad",
    pl: "Wyłącz pomiar aktywności",
    uk: "Вимкнути відстеження активності",
  } as Record<string, string>)[context.locale.toLowerCase().split(/[-_]/)[0]] ??
    "Disable activity tracking";
  const activityHtml = activityUrl
    ? `<a ses:no-track href="${escapeEmailHtml(activityUrl.href)}" ${
      colorAttributes("link")
    }>${activityLabel}</a>`
    : "";
  const organizer = escapeEmailHtml(context.organizer);
  const contact = escapeEmailHtml(context.replyTo);
  const footer =
    '<div style="padding:8px 0 16px;font-size:13px;line-height:1.4">' +
    `<div ${
      colorAttributes("divider", "border-top:1px solid;padding-top:12px;")
    }>` +
    `<p style="margin:0 0 8px"><strong>${organizer}</strong><br><a ses:no-track href="mailto:${contact}" ${
      colorAttributes("link")
    }>${contact}</a></p>` +
    `<p style="margin:0">${
      [linkHtml, unsubscribeHtml, activityHtml].filter(Boolean).join(" · ")
    }</p></div></div>`;
  const text = [
    newsletterLabel,
    substituteEmailSubject(draft.body, values),
    ...(draft.action ? [`${draft.action.label}: ${draft.action.url}`] : []),
    `${context.organizer}\n${context.replyTo}`,
    ...privacyUrls.map((url) => `${privacy}: ${url}`),
    unsubscribe ? `${unsubscribeLabel}: ${unsubscribe}` : unsubscribeLabel,
    ...(activityUrl ? [`${activityLabel}: ${activityUrl.href}`] : []),
  ].join("\n\n");
  // The authored wrapper owns message insets. Keep an inset for
  // wrapperless newsletters as part of the layout.
  const wrapper = usableEmailWrapper(context.wrapperHtml) ??
    '<div style="max-width: 680px; margin: 0 auto;"><div style="padding: 0 24px;">{{content}}</div></div>';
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
        html: newsletterLayoutHtml(
          draft,
          newsletterLabel,
          paragraphs,
          context.trackAction === true,
        ),
      },
      wrapper: { html: wrapper },
    },
    footer,
  );
  const expanded = prepared.subject.replace(
    /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/gu,
    " ",
  );
  return {
    ...prepared,
    html: withNewsletterColorScheme(prepared.html),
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
