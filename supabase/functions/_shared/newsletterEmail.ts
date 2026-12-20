import {
  compositionDocument,
  emailBrandProfile,
  type EmailComposition,
  type NewsletterPreset,
  newsletterPresets,
  normalizeComposition,
  renderComposition,
} from "./emailCompositionBlocks.ts";
import { emailGreeting } from "./emailCommunication.ts";
import { escapeEmailHtml } from "./emailActionLink.ts";
import { defaultEmailContentWrapper, usableEmailWrapper } from "./emailContentCompletion.ts";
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

type NewsletterEdition = {
  style: "digest" | "feature" | "bulletin";
  heading: string;
  sections: { heading: string; body: string }[];
};
export type NewsletterDraft = {
  subject: string;
  body: string;
  layout?: NewsletterLayout;
  images?: NewsletterImage[];
  action?: NewsletterAction;
  composition?: EmailComposition;
  edition?: NewsletterEdition;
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
};

const copy: Record<string, [string, string]> = {
  cs: ["Odhlásit odběr", "Ochrana osobních údajů"],
  sk: ["Odhlásiť odber", "Ochrana osobných údajov"],
  de: ["Abmelden", "Datenschutz"],
  es: ["Cancelar suscripción", "Privacidad"],
  pl: ["Zrezygnuj z subskrypcji", "Prywatność"],
  uk: ["Відписатися", "Конфіденційність"],
  en: ["Unsubscribe", "Privacy notice"],
};
const controls = /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u;

export function normalizeNewsletterDraft(
  value: unknown,
  live = false,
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
    (!live && (!draft.subject || !draft.body)) ||
    [...draft.subject].length > 160 ||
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
  const edition = (value as Record<string, unknown>).edition;
  if (edition != null) {
    const normalized = normalizeEdition(edition, live);
    if (!normalized || Object.hasOwn(value, "composition")) return null;
    draft.edition = normalized;
  }
  if (Object.hasOwn(value, "composition")) {
    const composition = normalizeComposition(
      (value as Record<string, unknown>).composition,
      "newsletter",
      draft,
      undefined,
      live,
    );
    if (
      !composition ||
      (!live && composition.kind === "invitation" && !draft.action) ||
      (live
        ? layout === "gallery"
        : layout !== (acceptedImages.length ? "featured" : "classic")) ||
      (!live && acceptedImages.some((image) => !image.alt)) ||
      (draft.action &&
        (/[?#]/.test(draft.action.url) || /<|>/.test(draft.action.label)))
    ) {
      return null;
    }
    draft.composition = composition;
  }
  return draft;
}

function normalizeEdition(value: unknown, live: boolean): NewsletterEdition | null {
  if (!value || typeof value !== "object") return null;
  const { style, heading, sections } = value as Record<string, unknown>;
  if (
    (style !== "digest" && style !== "feature" && style !== "bulletin") ||
    typeof heading !== "string" || !validLabel(heading, 120) ||
    (!live && !heading.trim()) || !Array.isArray(sections) || sections.length > 6
  ) return null;
  const normalized: NewsletterEdition = { style, heading: heading.trim(), sections: [] };
  for (const section of sections) {
    if (!section || typeof section !== "object") return null;
    const { heading, body } = section;
    if (
      typeof heading !== "string" || !validLabel(heading, 120) ||
      typeof body !== "string" || !validLabel(body.replace(/\r?\n/g, ""), 1200) ||
      (!live && (!heading.trim() || !body.trim()))
    ) return null;
    normalized.sections.push({ heading: heading.trim(), body: body.trim() });
  }
  return normalized;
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

function editionHtml(draft: NewsletterDraft, content: string, cta: string): string {
  const { style, heading, sections } = draft.edition!;
  const images = draft.images ?? [];
  const themes = {
    digest: { hero: "#1d3841", card: "#edf5f2", ink: "#25454b", serif: true },
    feature: { hero: "#473450", card: "#f6edf6", ink: "#493450", serif: true },
    bulletin: { hero: "#28395c", card: "#edf2fc", ink: "#293d63", serif: false },
  };
  const theme = themes[style];
  const titleFont = theme.serif ? "Georgia,serif" : "Arial,sans-serif";
  const hero = `<tr><td bgcolor="${theme.hero}" style="color:#ffffff;padding:30px 24px;font-family:${titleFont}"><h1 style="font-size:32px;line-height:1.15;margin:0">${escapeEmailHtml(heading)}</h1></td></tr>`;
  const lead = images[0] ? `<tr><td>${newsletterImage(images[0], 600)}</td></tr>` : "";
  const intro = `<tr><td style="padding:24px 20px 12px">${content}${style === "feature" ? cta : ""}</td></tr>`;
  const rows = sections.map((section, index) => {
    const photo = images[index + 1];
    const image = photo ? `<div style="margin-bottom:16px">${newsletterImage(photo, 540)}</div>` : "";
    const title = `<h2 style="margin:0 0 8px;font:700 23px/1.2 ${titleFont}">${escapeEmailHtml(section.heading)}</h2>`;
    const body = escapeEmailHtml(section.body).replaceAll("\n", "<br>");
    const card = style === "bulletin" ? "" : `bgcolor="${theme.card}" style="background-color:${theme.card};color:${theme.ink};"`;
    return `<tr><td style="padding:6px 12px"><table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr><td ${card}><div style="padding:16px">${image}${title}<p style="font-size:16px;line-height:1.55;margin:0">${body}</p></div></td></tr></table></td></tr>`;
  }).join("");
  const remaining = images.slice(sections.length + 1).map((photo) => `<tr><td style="padding:10px 12px">${newsletterImage(photo, 560)}</td></tr>`).join("");
  const closingAction = style !== "feature" && cta ? `<tr><td style="padding:2px 20px 16px">${cta}</td></tr>` : "";
  return `<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:600px;margin:0 auto">${style === "feature" ? lead + hero : hero + lead}${intro}${rows}${remaining}${closingAction}</table>`;
}

function newsletterLayoutHtml(
  draft: NewsletterDraft,
  content: string,
  trackAction: boolean,
): string {
  const images = draft.images ?? [];
  const layout = draft.layout ?? "classic";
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
  if (draft.edition) return editionHtml(draft, content, cta);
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
  return `<div style="padding-top:8px">${lead}${content}${gallery}${cta}</div>`;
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
  sampleActionLabel?: string,
): PreparedEmail {
  const language = context.locale.toLowerCase().split(/[-_]/)[0];
  const [unsubscribeLabel, privacy] = Object.hasOwn(copy, language)
    ? copy[language]
    : copy.en;
  const values = {
    occasionTitle: context.title,
    greeting: emailGreeting(
      resolveCommunicationTone(context.tone),
      context.locale,
    ),
  };
  const profile = draft.composition ? emailBrandProfile(context, draft.composition) : null;
  const privacyUrls = context.privacyUrls.filter((value) => {
    const url = URL.parse(value);
    return url?.protocol === "https:" && !url.username && !url.password;
  });
  const image = draft.images?.[0];
  const blocks = draft.composition && profile
    ? renderComposition(
      draft.composition,
      draft.body,
      values.greeting,
      profile,
      {
        contact: context.replyTo,
        action: draft.action
          ? { ...draft.action, track: context.trackAction === true }
          : sampleActionLabel
          ? { label: sampleActionLabel }
          : undefined,
        leadImageHtml: image ? newsletterImage(image, 620) : undefined,
        footerLinks: [
          ...privacyUrls.map((url) => ({ label: privacy, url })),
          { label: unsubscribeLabel, url: unsubscribe ?? undefined },
        ],
      },
    )
    : null;
  const paragraphs = draft.body.split(/\n{2,}/).map((part) =>
    `<p style="margin:0 0 12px;line-height:1.55">${
      escapeEmailHtml(part).replace(/\n/g, "<br>")
    }</p>`
  ).join("");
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
  const organizer = escapeEmailHtml(context.organizer);
  const contact = escapeEmailHtml(context.replyTo);
  const footer = blocks?.footer ??
    '<div style="padding:8px 0 16px;font-size:13px;line-height:1.4">' +
      `<div ${
        colorAttributes("divider", "border-top:1px solid;padding-top:12px;")
      }>` +
      `<p style="margin:0 0 8px"><strong>${organizer}</strong><br><a ses:no-track href="mailto:${contact}" ${
        colorAttributes("link")
      }>${contact}</a></p>` +
      `<p style="margin:0">${
        [linkHtml, unsubscribeHtml].filter(Boolean).join(" · ")
      }</p></div></div>`;
  const text = [
    ...(draft.edition ? [draft.edition.heading] : []),
    blocks?.text ?? substituteEmailSubject(draft.body, values),
    ...(draft.edition?.sections.map(({ heading, body }) => `${heading}\n${body}`) ?? []),
    ...(draft.action ? [`${draft.action.label}: ${draft.action.url}`] : []),
    `${context.organizer}\n${context.replyTo}`,
    ...privacyUrls.map((url) => `${privacy}: ${url}`),
    unsubscribe ? `${unsubscribeLabel}: ${unsubscribe}` : unsubscribeLabel,
  ].join("\n\n");
  // The authored wrapper owns message insets. Keep an inset for
  // wrapperless newsletters as part of the layout.
  const wrapper = profile?.wrapperHtml ??
    usableEmailWrapper(context.wrapperHtml) ??
    defaultEmailContentWrapper;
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
        html: blocks ? blocks.preheader + blocks.html : newsletterLayoutHtml(
          draft,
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
    html: draft.composition
      ? compositionDocument(prepared.html, draft.composition)
      : withNewsletterColorScheme(prepared.html),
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

const previewLabels: Record<string, readonly string[]> = {
  cs: [
    "Pozvánka na akci",
    "Připomenutí přihlášky",
    "Informace o akci",
    "Program akce",
    "Praktické informace",
    "Poděkování",
    "Přihlásit se",
  ],
  sk: [
    "Pozvánka na podujatie",
    "Pripomenutie prihlášky",
    "Informácie o podujatí",
    "Program podujatia",
    "Praktické informácie",
    "Poďakovanie",
    "Prihlásiť sa",
  ],
  en: [
    "Event invitation",
    "Registration reminder",
    "Event update",
    "Event program",
    "Practical information",
    "Thank you",
    "Register",
  ],
  de: [
    "Einladung zur Veranstaltung",
    "Erinnerung an die Anmeldung",
    "Aktuelles zur Veranstaltung",
    "Programm",
    "Praktische Informationen",
    "Dankeschön",
    "Anmelden",
  ],
  es: [
    "Invitación al evento",
    "Recordatorio de inscripción",
    "Información del evento",
    "Programa del evento",
    "Información práctica",
    "Agradecimiento",
    "Inscribirse",
  ],
  pl: [
    "Zaproszenie na wydarzenie",
    "Przypomnienie o zapisach",
    "Informacje o wydarzeniu",
    "Program wydarzenia",
    "Informacje praktyczne",
    "Podziękowanie",
    "Zapisz się",
  ],
  uk: [
    "Запрошення на подію",
    "Нагадування про реєстрацію",
    "Інформація про подію",
    "Програма події",
    "Практична інформація",
    "Подяка",
    "Зареєструватися",
  ],
};

/** Template tiles use the same verified sender, inherited wrapper and renderer as the live draft. */
export function renderNewsletterTemplatePreviews(
  draft: NewsletterDraft,
  context: NewsletterContext,
  palette?: EmailComposition["palette"],
) {
  const language = context.locale.toLowerCase().split(/[-_]/)[0];
  const labels = Object.hasOwn(previewLabels, language)
    ? previewLabels[language]
    : previewLabels.en;
  const excerpt = (text: string, limit: number) =>
    [...text.replace(/[{}]/g, "")].slice(0, limit).join("").trim();
  const title = excerpt(context.title, 80);
  const body = excerpt(draft.body, 130) || title;
  const tiles = Object.entries(newsletterPresets).map(([id, kind], index) => {
    const preset = id as NewsletterPreset;
    const current =
      (draft.composition?.preset ?? draft.composition?.kind) === preset
        ? draft.composition
        : undefined;
    const html = renderNewsletter(
      {
        subject: title,
        body,
        composition: {
          kind,
          preset,
          heading: excerpt(current?.heading || labels[index], 80),
          summary: excerpt(current?.summary || title, 100),
          when: current?.when,
          where: current?.where,
          palette: palette ?? draft.composition?.palette,
        },
      },
      context,
      "",
      null,
      false,
      kind === "invitation" ? labels[6] : undefined,
    ).html;
    return [preset, html];
  });
  return {
    blank: renderNewsletter({ subject: title, body }, context, "", null).html,
    ...Object.fromEntries(tiles) as Record<NewsletterPreset, string>,
  };
}
