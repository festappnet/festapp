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
  document?: NewsletterDocument;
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
  const rich = Object.hasOwn(value, "document")
    ? parseDocument((value as Record<string, unknown>).document)
    : undefined;
  if (rich === null) return null;
  if (rich && !live && !rich.hasText && !rich.images.some(({ alt }) => alt)) {
    return null;
  }
  const draft: NewsletterDraft = {
    subject: subject.normalize("NFC").trim(),
    body: rich?.text ?? body.replace(/\r\n?/g, "\n").normalize("NFC").trim(),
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
    images.length > (rich ? 3 : layouts[layout as NewsletterLayout])
  ) return null;
  if (layout !== "classic") draft.layout = layout as NewsletterLayout;
  const acceptedImages: NewsletterImage[] = rich?.images ?? [];
  if (rich) {
    draft.document = rich.document;
    // A saved draft contains the derived images. Never trust a parallel list
    // supplied by the editor to grant image access or add a second gallery.
  } else {
    for (const candidate of images) {
      if (!candidate || typeof candidate !== "object") return null;
      const { url, alt = "" } = candidate as Record<string, unknown>;
      const image = normalizeImage(url, alt);
      if (!image) return null;
      acceptedImages.push(image);
    }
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
      (!rich && (live
        ? layout === "gallery"
        : layout !== (acceptedImages.length ? "featured" : "classic"))) ||
      (!live && acceptedImages.some((image) => !image.alt)) ||
      (draft.action &&
        (/[?#]/.test(draft.action.url) || /<|>/.test(draft.action.label)))
    ) {
      return null;
    }
    draft.composition = composition;
  }
  // SQL caps the whole command at 90 kB, including base64 sealed content.
  if (rich && new TextEncoder().encode(JSON.stringify(draft)).length > 60000) return null;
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

function normalizeImage(url: unknown, alt: unknown): NewsletterImage | null {
  if (
    typeof url !== "string" || url.length > 512 ||
    !/^https:\/\/(?:a\.)?img\.festapp\.net\/images\/[a-zA-Z0-9._/-]+$/.test(url) ||
    url.split("/").some((part) => part === "." || part === "..") ||
    typeof alt !== "string" || !validLabel(alt, 160)
  ) return null;
  return { url, alt: alt.trim() };
}

type NewsletterDocumentMark =
  | { type: "bold" | "italic" | "strike" | "underline" }
  | { type: "link"; attrs: { href: string } };
type NewsletterDocumentNode = {
  type: string;
  attrs?: Record<string, string | number>;
  text?: string;
  marks?: NewsletterDocumentMark[];
  content?: NewsletterDocumentNode[];
};
type NewsletterDocument = { type: "doc"; content: NewsletterDocumentNode[] };

const tags = {
  bold: "strong",
  italic: "em",
  strike: "s",
  underline: "u",
} as const;
const blocks = [
  "paragraph",
  "heading",
  "bulletList",
  "orderedList",
  "blockquote",
  "horizontalRule",
  "image",
];
const inline = ["text", "hardBreak"];

function record(value: unknown): value is Record<string, unknown> {
  return !!value && typeof value === "object" && !Array.isArray(value);
}

function normalizeMarks(input: unknown): NewsletterDocumentMark[] | null {
  if (!Array.isArray(input) || input.length > 5) return null;
  const marks: NewsletterDocumentMark[] = [];
  for (const mark of input) {
    if (
      !record(mark) || typeof mark.type !== "string" ||
      marks.some(({ type }) => type === mark.type)
    ) return null;
    if (mark.type === "link") {
      const href = record(mark.attrs) && mark.attrs.href;
      if (
        typeof href !== "string" || href.length > 2048 || controls.test(href) ||
        /[{}]/.test(href) || !/^https:\/\//i.test(href)
      ) return null;
      const link = URL.parse(href);
      if (
        !link || link.protocol !== "https:" || link.username || link.password ||
        link.href.length > 2048
      ) return null;
      marks.push({ type: "link", attrs: { href: link.href } });
    } else if (Object.hasOwn(tags, mark.type)) {
      marks.push({ type: mark.type as keyof typeof tags });
    } else return null;
  }
  return marks;
}

type NewsletterDocumentFragment = { node: NewsletterDocumentNode; html: string; text: string };

// Rebuild both the stored document and the email from the same closed set of
// nodes. Never interpolate editor-provided HTML, styles, or arbitrary attributes.
function newsletterDocument(
  input: unknown,
  imageFrom: (url: unknown, alt: unknown) => NewsletterImage | null,
  renderImage: (image: NewsletterImage, width: number) => string,
  linkStyle: string,
) {
  const images: NewsletterImage[] = [];
  let nodes = 0, hasText = false;
  function visit(
    value: unknown,
    allowed: string[],
    depth: number,
  ): NewsletterDocumentFragment | null {
    if (
      ++nodes > 512 || depth > 12 || !record(value) ||
      typeof value.type !== "string" || !allowed.includes(value.type)
    ) return null;
    const type = value.type;
    const attrs = value.attrs ?? {};
    if (!record(attrs)) return null;
    const node: NewsletterDocumentNode = { type };
    const children = value.content === undefined ? [] : value.content;
    if (
      !Array.isArray(children) || children.length > 512 ||
      (type !== "text" && value.text !== undefined) ||
      (!inline.includes(type) && value.marks !== undefined)
    ) return null;

    if (inline.includes(type)) {
      if (children.length) return null;
      const marks = normalizeMarks(
        value.marks === undefined ? [] : value.marks,
      );
      if (!marks) return null;
      if (marks.length) node.marks = marks;
      let text = "\n", html = "<br>";
      if (type === "text") {
        if (
          typeof value.text !== "string" || !value.text ||
          controls.test(value.text)
        ) return null;
        text = node.text = value.text.normalize("NFC");
        if (text.trim()) hasText = true;
        html = escapeEmailHtml(text);
      }
      for (const mark of marks) {
        if (mark.type === "link") {
          html = `<a ses:no-track href="${
            escapeEmailHtml(mark.attrs.href)
          }" ${linkStyle}>${html}</a>`;
          if (type === "text" && text !== mark.attrs.href) {
            text += ` (${mark.attrs.href})`;
          }
        } else {
          const tag = tags[mark.type];
          html = `<${tag}>${html}</${tag}>`;
        }
      }
      return { node, html, text };
    }
    if (type === "image") {
      const image = imageFrom(attrs.src, attrs.alt ?? "");
      if (!image || images.length >= 3 || children.length) return null;
      images.push(image);
      node.attrs = { src: image.url, alt: image.alt };
      return { node, html: renderImage(image, 600), text: image.alt };
    }
    if (type === "horizontalRule") {
      return children.length ? null : {
        node,
        html: '<hr style="border:0;border-top:1px solid #999;margin:18px 0">',
        text: "---",
      };
    }

    const isList = type === "bulletList" || type === "orderedList";
    const isInlineParent = type === "paragraph" || type === "heading";
    if (!children.length && !isInlineParent && type !== "doc") return null;
    const accepts = isList ? ["listItem"] : isInlineParent ? inline : blocks;
    const parts: NewsletterDocumentFragment[] = [];
    for (const child of children) {
      const part = visit(child, accepts, depth + 1);
      if (!part) return null;
      parts.push(part);
    }
    if (parts.length || type === "doc") node.content = parts.map((p) => p.node);
    let html = parts.map((p) => p.html).join("");
    let text = parts.map((p) => p.text).join(
      isInlineParent ? "" : type === "doc" ? "\n\n" : "\n",
    );
    let alignment = "";
    if (isInlineParent && attrs.textAlign != null) {
      const { textAlign } = attrs;
      if (
        textAlign !== "left" && textAlign !== "center" && textAlign !== "right"
      ) return null;
      node.attrs = { textAlign };
      alignment = `text-align:${textAlign};`;
    }
    switch (type) {
      case "doc":
        break;
      case "paragraph":
        html = `<p style="${alignment}margin:0 0 12px;line-height:1.55">${
          html || "<br>"
        }</p>`;
        break;
      case "heading": {
        const level = attrs.level;
        if (level !== 1 && level !== 2 && level !== 3) return null;
        node.attrs = { ...node.attrs, level };
        html =
          `<h${level} style="${alignment}margin:16px 0 10px;line-height:1.25;font-size:${
            [28, 23, 19][level - 1]
          }px">${html}</h${level}>`;
        break;
      }
      case "blockquote":
        html =
          `<blockquote style="margin:12px 0;border-left:3px solid #999;padding-left:14px">${html}</blockquote>`;
        text = text.replace(/^/gm, "> ");
        break;
      case "listItem":
        if (parts[0].node.type !== "paragraph") return null;
        html = `<li>${html}</li>`;
        break;
      case "orderedList":
      case "bulletList": {
        const ordered = type === "orderedList";
        const start = attrs.start ?? 1;
        if (
          typeof start !== "number" || !Number.isInteger(start) || start < 1 ||
          start > 9999
        ) return null;
        if (ordered) node.attrs = { start };
        const tag = ordered ? "ol" : "ul";
        html = `<${tag}${
          ordered ? ` start="${start}"` : ""
        } style="padding-left:24px;margin:0 0 12px">${html}</${tag}>`;
        text = parts.map((p, i) =>
          `${ordered ? start + i + "." : "-"} ${
            p.text.replaceAll("\n", "\n  ")
          }`
        ).join("\n");
        break;
      }
      default:
        return null;
    }
    return { node, html, text };
  }
  const result = visit(input, ["doc"], 0);
  if (!result) return null;
  return {
    document: result.node as NewsletterDocument,
    images,
    hasText,
    html: result.html,
    text: result.text.trim(),
  };
}

function parseDocument(value: unknown) {
  return newsletterDocument(value, normalizeImage, newsletterImage, colorAttributes("link"));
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
  digest: [
    "background-color:#edf5f2;color:#1d3841",
    "background-color:#192e30;color:#d4ede6",
  ],
  digestAction: [
    "background-color:#1d3841;color:#ffffff",
    "background-color:#a9dfd0;color:#142d27",
  ],
  feature: [
    "background-color:#f8f1f5;color:#473450",
    "background-color:#302335;color:#f8e6f4",
  ],
  featureAction: [
    "background-color:#473450;color:#ffffff",
    "background-color:#efc9e6;color:#302335",
  ],
  bulletinAction: [
    "background-color:#28395c;color:#ffffff",
    "background-color:#a9cdff;color:#152743",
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
  invitation: [
    "background-color:#fff8f1;color:#2d2421",
    "background-color:#292121;color:#f6e8df",
  ],
  programme: [
    "background-color:#f8f8ef;color:#282d22",
    "background-color:#242a21;color:#e9eddf",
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
  const feature = style === "feature";
  const bulletin = style === "bulletin";
  const titleFont = bulletin ? "Arial,sans-serif" : "Georgia,serif";
  const table = '<table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0"';
  const header = feature
    ? colorAttributes("feature", "text-align:center;padding:26px 5% 8px;")
    : bulletin
    ? colorAttributes("bulletinAction", "border-top:5px solid #78bafa;padding:18px 4%;")
    : colorAttributes("digest", "border-top:6px double #387568;padding:24px 4%;");
  const size = feature ? 38 : bulletin ? 27 : 34;
  const hero = `<tr><td ${header}><h1 style="font-family:${titleFont};font-size:${size}px;line-height:1.15;letter-spacing:-0.6px;margin:0">${escapeEmailHtml(heading)}</h1></td></tr>`;
  const lead = images[0] ? `<tr><td>${newsletterImage(images[0], 600)}</td></tr>` : "";
  const introStyle = feature
    ? colorAttributes("feature", "padding:6px 6% 28px;font-size:17px;")
    : `style="padding:20px 4% 8px;font-size:${bulletin ? 16 : 17}px"`;
  const intro = `<tr><td ${introStyle}>${content}${feature && cta ? `<div style="text-align:center">${cta}</div>` : ""}</td></tr>`;
  const rows = sections.map((section, index) => {
    const photo = images[index + 1];
    const title = `<h2 style="margin:0 0 8px;font-family:${titleFont};font-size:${bulletin ? 19 : 25}px;line-height:1.2">${escapeEmailHtml(section.heading)}</h2>`;
    const body = `<p style="font-size:16px;line-height:1.55;margin:0">${escapeEmailHtml(section.body).replaceAll("\n", "<br>")}</p>`;
    if (feature) {
      const image = photo ? `<tr><td>${newsletterImage(photo, 600)}</td></tr>` : "";
      const inset = "padding:24px 6%;";
      const prose = photo ? `style="${inset}"` : colorAttributes("divider", "border-top:1px solid;" + inset);
      return `${image}<tr><td ${prose}>${title}${body}</td></tr>`;
    }
    const image = photo && !bulletin
      ? `<div style="margin-bottom:14px">${newsletterImage(photo, 552)}</div>`
      : "";
    const thumbnail = photo && bulletin
      ? `<td valign="top" width="28%" style="padding-left:4%">${newsletterImage(photo, 155)}</td>`
      : "";
    if (!bulletin) {
      const strip = colorAttributes("digest", "padding:13px 15px;");
      return `<tr><td style="padding:12px 4%"><div ${strip}>${title}</div><div style="padding-top:12px">${image}${body}</div></td></tr>`;
    }
    const divider = colorAttributes("divider", "border-top:1px solid;padding:16px 0;");
    return `<tr><td style="padding:0 4%"><div ${divider}>${table} style="table-layout:fixed"><tr><td valign="top">${title}${body}</td>${thumbnail}</tr></table></div></td></tr>`;
  }).join("");
  const remaining = images.slice(sections.length + 1).map((photo) =>
    `<tr><td style="padding-bottom:12px">${newsletterImage(photo, 600)}</td></tr>`
  ).join("");
  const closingAction = !feature && cta ? `<tr><td style="padding:0 4% 16px">${cta}</td></tr>` : "";
  const base = colorAttributes("canvas", "max-width:600px;margin:0 auto;table-layout:fixed;font:16px/1.55 Arial,sans-serif;text-align:left;overflow-wrap:anywhere;word-break:break-word;");
  return `${table} ${base}>${feature ? lead + hero : hero + lead}${intro}${rows}${remaining}${closingAction}</table>`;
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
        `${draft.edition?.style ?? layout}Action`,
        "display:inline-block;padding:12px 20px;border-radius:6px;font-weight:bold;text-decoration:none;",
      )
    }>${escapeEmailHtml(draft.action.label)}</a></p>`
    : "";
  if (draft.document) {
    const style = draft.edition?.style;
    const inset = "padding:20px 4%;overflow-wrap:anywhere;";
    const attrs = style === "feature"
      ? colorAttributes("invitation", inset + "border-top:5px solid #8a433b;font:16px/1.55 Arial,sans-serif;")
      : style === "digest"
      ? colorAttributes("programme", inset + "border-top:5px solid #687142;font:16px/1.55 Arial,sans-serif;")
      : style === "bulletin"
      ? colorAttributes("canvas", inset + "border-top:5px solid #78bafa;")
      : 'style="padding-top:8px;overflow-wrap:anywhere"';
    return `<div ${attrs}>${content}${cta}</div>`;
  }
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
  const blocks = !draft.document && draft.composition && profile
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
  const rich = draft.document ? parseDocument(draft.document) : undefined;
  if (rich === null) throw new Error("newsletter_invalid_document");
  const paragraphs = rich?.html ?? draft.body.split(/\n{2,}/).map((part) =>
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
  const edition = rich ? undefined : draft.edition;
  const text = [
    ...(edition ? [edition.heading] : []),
    blocks?.text ?? substituteEmailSubject(rich?.text ?? draft.body, values),
    ...(edition?.sections.map(({ heading, body }) => `${heading}\n${body}`) ?? []),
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
