import { usableEmailWrapper } from "./emailContentCompletion.ts";
import { escapeEmailHtml } from "./emailActionLink.ts";
import compositionContract from "../../../packages/festapp_contracts/email-composition-blocks.json" with {
  type: "json",
};

// Author input is always plain text. Links, identity, banners and statutory
// footers are supplied by the owning message family after this step.
const limits = { heading: 100, summary: 140, when: 100, where: 160, note: 300 };
type CompositionPalette = { primary: string; secondary: string };
export const newsletterPresets = compositionContract.presets as Record<
  keyof typeof compositionContract.presets,
  "invitation" | "information"
>;
export type NewsletterPreset = keyof typeof newsletterPresets;
export type EmailComposition = {
  kind: "invitation" | "information" | "arrival";
  occasionId?: number;
  heading: string;
  summary: string;
  when?: string;
  where?: string;
  note?: string;
  palette?: CompositionPalette;
  preset?: NewsletterPreset;
};

const invalidText =
  /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]|\{\{|\}\}|\$\{|<\/?[a-z!]|(?:https?|ftp|mailto|tel|data):|\bwww\./iu;

export function normalizeCompositionPalette(
  value: unknown,
): CompositionPalette | null {
  if (!value || typeof value !== "object" || Object.keys(value).length !== 2) {
    return null;
  }
  const { primary, secondary } = value as Record<string, unknown>;
  const hex = /^#[0-9a-f]{6}$/i;
  if (
    typeof primary !== "string" || !hex.test(primary) ||
    typeof secondary !== "string" || !hex.test(secondary)
  ) return null;
  return { primary: primary.toUpperCase(), secondary: secondary.toUpperCase() };
}

export function normalizeComposition(
  value: unknown,
  family: "newsletter" | "buyer_notice",
  draft: { subject: string; body: string },
  allowed: (text: string) => boolean = () => true,
  live = false,
): EmailComposition | null {
  if (!value || typeof value !== "object" || Array.isArray(value)) return null;
  const raw = value as Record<string, unknown>;
  const newsletter = family === "newsletter";
  if (
    newsletter
      ? (raw.kind !== "invitation" && raw.kind !== "information") ||
        (!(live && !Object.hasOwn(raw, "occasionId")) &&
          (!Number.isSafeInteger(raw.occasionId) || Number(raw.occasionId) < 1))
      : raw.kind !== "arrival" || Object.hasOwn(raw, "occasionId")
  ) return null;
  if (
    Object.keys(raw).some((k) =>
      k !== "kind" && k !== "occasionId" && k !== "palette" && k !== "preset" &&
      !Object.hasOwn(limits, k)
    ) || invalidText.test(draft.subject) ||
    invalidText.test(draft.body.replaceAll("\n", ""))
  ) return null;
  const result: EmailComposition = {
    kind: raw.kind as EmailComposition["kind"],
    ...(newsletter && Object.hasOwn(raw, "occasionId")
      ? { occasionId: Number(raw.occasionId) }
      : {}),
    heading: "",
    summary: "",
  };
  if (Object.hasOwn(raw, "preset")) {
    if (
      !newsletter || typeof raw.preset !== "string" ||
      !Object.hasOwn(newsletterPresets, raw.preset) ||
      newsletterPresets[raw.preset as NewsletterPreset] !== raw.kind
    ) return null;
    result.preset = raw.preset as NewsletterPreset;
  }
  if (Object.hasOwn(raw, "palette")) {
    const palette = normalizeCompositionPalette(raw.palette);
    if (!palette) return null;
    result.palette = palette;
  }
  let bytes = new TextEncoder().encode(draft.body).length;
  for (const key of Object.keys(limits) as Array<keyof typeof limits>) {
    const field = raw[key];
    const optional = live || key === "note" ||
      (result.kind === "information" && (key === "when" || key === "where"));
    if (field === undefined && optional) continue;
    if (typeof field !== "string" || invalidText.test(field)) return null;
    const text = field.normalize("NFC").trim();
    if (!text && optional) continue;
    if (!text || [...text].length > limits[key] || !allowed(text)) return null;
    bytes += new TextEncoder().encode(text).length;
    result[key] = text;
  }
  return bytes <= (newsletter ? 24000 : 8000) ? result : null;
}

// Transactional templates retain their own trusted markup. Escape values once
// here before giving them to a family-owned button or paragraph.
export function emailTextParagraph(text: string, style = "") {
  const attrs = style ? ` style="${style}"` : "";
  return `<p${attrs}>${escapeEmailHtml(text).replaceAll("\n", "<br>")}</p>`;
}

export function emailActionBlock(
  url: string,
  label: string,
  button: (escapedUrl: string, escapedLabel: string) => string,
) {
  return button(escapeEmailHtml(url), escapeEmailHtml(label));
}

export function emailFact(label: string, value: string) {
  return `${label}: ${value}`;
}

const labels: Record<string, [string, string]> = {
  cs: ["Kdy", "Kde"],
  sk: ["Kedy", "Kde"],
  en: ["When", "Where"],
  de: ["Wann", "Wo"],
  es: ["Cuándo", "Dónde"],
  pl: ["Kiedy", "Gdzie"],
  uk: ["Коли", "Де"],
};

const compositionThemes = {
  invitation: {
    hero: ["#fffaf3", "#1b2845", "#222732", "#f3ebda"],
    facts: ["#edf2f8", "#303d54", "#2d3447", "#e7edf8"],
    button: ["#25334f", "#fff8f1", "#ecc78b", "#362819"],
  },
  information: {
    hero: ["#e7eef0", "#263953", "#272f3a", "#eaf1fa"],
    facts: ["#edf3f4", "#30494d", "#29343a", "#e6eef1"],
    button: ["#2b405b", "#fffaf0", "#b6c8ee", "#202e4a"],
  },
  arrival: {
    hero: ["#eef0e9", "#253554", "#2b3240", "#eef2ff"],
    facts: ["#e7ebea", "#283c60", "#2b354b", "#e1eaff"],
    button: ["#344a73", "#ffffff", "#b6c8ee", "#202e4a"],
  },
} as const;

const commonColors = {
  canvas: ["#eef0f4", "#24334e", "#161a22", "#eef0f4"],
  body: ["#fffdf9", "#303844", "#222732", "#f0f2f5"],
  footer: ["#f2f4f7", "#3a465e", "#292f3b", "#e7ebf1"],
} as const;

type CompositionColors = readonly [string, string, string, string];
type CompositionTheme = Record<"hero" | "facts" | "button", CompositionColors>;

function channels(hex: string) {
  return [1, 3, 5].map((index) => parseInt(hex.slice(index, index + 2), 16));
}

function tint(color: string, neutral: string, weight: number) {
  const base = channels(neutral);
  return "#" +
    channels(color).map((value, i) =>
      Math.round(weight * value + (1 - weight) * base[i]).toString(16).padStart(
        2,
        "0",
      )
    ).join("");
}

function readableText(color: string): string {
  const rgb = channels(color).map((channel) => {
    const value = channel / 255;
    return value <= 0.04045 ? value / 12.92 : ((value + 0.055) / 1.055) ** 2.4;
  });
  const luminance = 0.2126 * rgb[0] + 0.7152 * rgb[1] + 0.0722 * rgb[2];
  return (luminance + 0.05) / 0.05 >= 1.05 / (luminance + 0.05)
    ? "#000000"
    : "#ffffff";
}

function themedColors(light: string, dark: string): CompositionColors {
  return [light, readableText(light), dark, readableText(dark)];
}

function compositionSurfaces(palette: EmailComposition["palette"]) {
  const accent = palette?.primary ?? "#25334f";
  const mark = palette
    ? themedColors(accent, tint(accent, "#ffffff", 0.55))
    : themedColors("#98601f", "#efbd75");
  const footer = palette
    ? themedColors(
      tint(accent, "#ffffff", 0.08),
      tint(accent, "#292f3b", 0.12),
    )
    : commonColors.footer;
  return {
    body: commonColors.body,
    canvas: palette
      ? themedColors(
        tint(accent, "#ffffff", 0.12),
        tint(accent, "#212121", 0.05),
      )
      : commonColors.canvas,
    footer,
    link: footer,
    mark,
    outline: tint(accent, "#ffffff", 0.24),
    darkOutline: tint(accent, "#515560", 0.2),
  };
}

function compositionTheme(
  { kind, palette, preset }: EmailComposition,
): CompositionTheme {
  if (!palette) {
    const base = compositionThemes[kind];
    switch (preset) {
      case "registrationReminder":
        return {
          ...base,
          hero: themedColors("#f9e6d9", "#392d31"),
          button: themedColors("#704339", "#e3b2a1"),
        };
      case "program":
        return {
          ...base,
          hero: themedColors("#e7ece1", "#243933"),
          button: themedColors("#34574a", "#adcfbd"),
        };
      case "practical":
        return {
          ...base,
          hero: themedColors("#eaf0f3", "#293749"),
          facts: themedColors("#e0e9ed", "#293749"),
        };
      case "thanks":
        return {
          ...base,
          hero: themedColors("#f4e9e9", "#382d3a"),
          button: themedColors("#653e57", "#e4bccd"),
        };
      default:
        return base;
    }
  }
  const { primary, secondary } = palette;
  const paperHero = preset === "thanks" ||
    (kind === "invitation" && preset !== "registrationReminder");
  // Match the public form's treatment of brand colors on large surfaces.
  const lightSurface = (color: string) => tint(color, "#ffffff", 0.12);
  const darkSurface = (color: string) => tint(color, "#212121", 0.05);
  return {
    hero: [
      tint(primary, "#fffdf9", paperHero ? 0.07 : 0.16),
      tint(primary, "#1b2845", 0.24),
      tint(primary, "#222732", paperHero ? 0.09 : 0.16),
      "#f3f1ec",
    ],
    facts: themedColors(
      lightSurface(tint(primary, secondary, 0.45)),
      darkSurface(secondary),
    ),
    button: themedColors(primary, tint(primary, "#ffffff", 0.55)),
  };
}

function compositionColor(
  name: string,
  [background, foreground, darkBackground, darkForeground]: CompositionColors,
  style = "",
) {
  return `class="festapp-composition-${name}" style="${style}background-color:${background};color:${foreground}" data-festapp-dark-style="background-color:${darkBackground};color:${darkForeground}"`;
}

export function compositionDocument(
  html: string,
  composition: EmailComposition,
) {
  const { outline: _, darkOutline, ...surfaces } = compositionSurfaces(
    composition.palette,
  );
  const darkRules = Object.entries({
    ...surfaces,
    ...compositionTheme(composition),
  })
    .map(([name, [, , background, foreground]]) =>
      `.festapp-composition-${name}{background-color:${background}!important;color:${foreground}!important;}`
    ).join("");
  const head =
    '<meta name="color-scheme" content="light dark"><meta name="supported-color-schemes" content="light dark">' +
    "<style>" +
    "@media screen and (min-width:540px){.festapp-composition-hero,.festapp-composition-body,.festapp-composition-footer{padding-left:40px!important;padding-right:40px!important}.festapp-composition-title{font-size:40px!important}}" +
    `@media (prefers-color-scheme:dark){${darkRules}.festapp-composition-card{background-color:${darkOutline}!important}.festapp-composition-card-surface{background-color:${
      surfaces.body[2]
    }!important}.festapp-composition-button{background-image:none!important}}</style>`;
  if (/<\/head\s*>/i.test(html)) {
    return html.replace(/<\/head\s*>/i, (end) => head + end);
  }
  if (/<html(?:\s[^>]*)?>/i.test(html)) {
    return html.replace(
      /<html(?:\s[^>]*)?>/i,
      (start) => `${start}<head>${head}</head>`,
    );
  }
  return `<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">${head}</head><body style="margin:0">${html}</body></html>`;
}

// The saved wrapper supplies the inherited visual identity. The fallback keeps
// the same card and readable organizer name when no banner has been configured.
export function emailBrandProfile(context: {
  title: string;
  organizer?: string;
  locale: string;
  wrapperHtml?: string | null;
}, composition: EmailComposition) {
  const name = context.organizer || context.title;
  const wrapper = usableEmailWrapper(context.wrapperHtml);
  const { canvas } = compositionSurfaces(composition.palette);
  return {
    name,
    locale: context.locale,
    wrapperHtml: wrapper ??
      `<table role="presentation" width="100%" cellpadding="0" cellspacing="0" ${
          compositionColor(
            "canvas",
            canvas,
            "width:100%;",
          )
        }><tr><td align="center" style="padding:32px 16px 42px">` +
        '<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="width:100%;max-width:620px;margin:0 auto;table-layout:fixed">' +
        '<tr><td align="left" style="padding:0 6px 14px;font-family:Georgia,serif;font-size:23px;font-weight:700;line-height:1.26;letter-spacing:-.03em;overflow-wrap:anywhere">' +
        escapeEmailHtml(name).replaceAll("{", "&#123;").replaceAll(
          "}",
          "&#125;",
        ) +
        "</td></tr><tr><td>{{content}}</td></tr></table></td></tr></table>",
    textName: wrapper ? "" : name,
  };
}

type CompositionAction = { label: string; url?: string; track?: boolean };
type FooterLink = { label: string; url?: string };

function renderCompositionButton(
  action: CompositionAction,
  theme: CompositionTheme,
  centered: boolean,
  palette: EmailComposition["palette"],
) {
  const [background, foreground] = theme.button;
  const highlight = tint(
    background,
    foreground === "#000000" ? "#ffffff" : palette ? "#17233b" : "#8c531a",
    palette ? 0.70 : 0.32,
  );
  const actionTag = action.url ? "a" : "span";
  const link = action.url
    ? `${action.track ? "" : " ses:no-track"} href="${
      escapeEmailHtml(action.url)
    }"`
    : "";
  return `<table role="presentation" cellpadding="0" cellspacing="0"${
    centered ? ' align="center"' : ""
  } style="max-width:100%;margin:24px ${
    centered ? "auto" : "0"
  } 2px"><tr><td bgcolor="${background}" ${
    compositionColor(
      "button",
      theme.button,
      "border-radius:11px;mso-padding-alt:15px 26px;box-shadow:0 8px 18px rgba(34,28,23,.18);",
    )
  }>` +
    `<${actionTag}${link} data-festapp-action-gradient="${background},${highlight},${foreground}" ${
      compositionColor(
        "button",
        theme.button,
        `display:block;padding:15px 26px;border-radius:11px;font:700 15px/1.45 Arial,sans-serif;text-decoration:none;mso-padding-alt:0;overflow-wrap:anywhere;background-image:linear-gradient(135deg,${background} 12%,${highlight} 100%);`,
      )
    }>` +
    escapeEmailHtml(action.label) + `</${actionTag}></td></tr></table>`;
}

function renderCompositionFooter(
  name: string,
  email: string,
  links: FooterLink[],
  surfaces: ReturnType<typeof compositionSurfaces>,
): string {
  const linkStyle = compositionColor(
    "link",
    surfaces.link,
    "text-decoration:underline;",
  );
  const contact = escapeEmailHtml(email);
  const items = links.map(({ label, url }) =>
    url
      ? `<a ses:no-track href="${escapeEmailHtml(url)}" ${linkStyle}>${
        escapeEmailHtml(label)
      }</a>`
      : `<span>${escapeEmailHtml(label)}</span>`
  );
  return `<tr><td ${
    compositionColor(
      "footer",
      surfaces.footer,
      "padding:24px 24px 28px;font:12px/1.65 Arial,sans-serif;overflow-wrap:anywhere;text-align:center;",
    )
  }>` +
    `<p style="margin:0 0 4px;font:700 16px/1.3 Georgia,serif">${
      escapeEmailHtml(name)
    }</p><p style="margin:0"><a ses:no-track href="mailto:${contact}" ${linkStyle}>${contact}</a></p>` +
    (items.length
      ? `<p style="margin:11px 0 0">${items.join(" &nbsp;·&nbsp; ")}</p>`
      : "") +
    "</td></tr>";
}

export function renderComposition(
  composition: EmailComposition,
  body: string,
  greeting: string,
  profile: ReturnType<typeof emailBrandProfile>,
  options: {
    contact: string;
    action?: CompositionAction;
    footerLinks?: FooterLink[];
    leadImageHtml?: string;
  },
) {
  const { heading, summary, when, where, note, kind, preset } = composition;
  const language = profile.locale.toLowerCase().split(/[-_]/)[0];
  const [time, place] = Object.hasOwn(labels, language)
    ? labels[language]
    : labels.en;
  const theme = compositionTheme(composition);
  const surfaces = compositionSurfaces(composition.palette);
  const centered =
    (kind === "invitation" && preset !== "registrationReminder") ||
    preset === "thanks";
  const factsFirst = kind !== "invitation" || preset === "registrationReminder";
  const facts = [
    ...(when ? [{ label: time, value: when }] : []),
    ...(where ? [{ label: place, value: where }] : []),
  ];
  const textFacts = facts.map(({ label, value }) => emailFact(label, value));
  const dateInHeading = kind === "invitation" &&
    preset !== "registrationReminder" && !!when;
  const detailFacts = dateInHeading ? facts.slice(1) : facts;
  const factBlock = detailFacts.length
    ? `<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="width:100%;table-layout:fixed;margin:0 0 22px"><tr><td ${
      compositionColor(
        "facts",
        theme.facts,
        "padding:16px 19px;border-radius:12px;font-family:Georgia,serif;font-size:17px;line-height:1.45;overflow-wrap:anywhere;",
      )
    }>` +
      detailFacts.map(({ label, value }, i) =>
        `<p style="margin:${
          i ? "11px" : "0"
        } 0 0"><strong style="display:block;font-family:Arial,sans-serif;font-size:11px;letter-spacing:.09em;text-transform:uppercase">${label}</strong>${
          escapeEmailHtml(value)
        }</p>`
      ).join("") + "</td></tr></table>"
    : "";
  const intro = [greeting ? `${greeting},` : "", ...body.split(/\n{2,}/)]
    .filter(Boolean);
  const paragraph = (value: string) =>
    emailTextParagraph(value, "margin:0 0 13px");
  const button = options.action
    ? renderCompositionButton(
      options.action,
      theme,
      centered,
      composition.palette,
    )
    : "";
  return {
    preheader:
      `<div aria-hidden="true" style="display:none;max-height:0;overflow:hidden;mso-hide:all">${
        escapeEmailHtml(summary)
      }</div>`,
    html:
      `<div class="festapp-composition-card" style="max-width:620px;margin:0 auto;overflow:hidden;padding:1px;border-radius:18px;background-color:${surfaces.outline};box-sizing:border-box;box-shadow:0 12px 36px rgba(24,33,48,.09)" data-festapp-dark-style="background-color:${surfaces.darkOutline}">` +
      `<div class="festapp-composition-card-surface" style="overflow:hidden;border-radius:17px;background-color:${
        surfaces.body[0]
      }" data-festapp-dark-style="background-color:${surfaces.body[2]}">` +
      '<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="width:100%;table-layout:fixed;border-collapse:separate;border-spacing:0;margin:0">' +
      `<tr aria-hidden="true"><td ${
        compositionColor(
          "mark",
          surfaces.mark,
          "height:5px;font-size:1px;line-height:5px;",
        )
      }>&nbsp;</td></tr>` +
      `<tr><td ${
        compositionColor(
          "hero",
          theme.hero,
          "padding:30px 24px 24px;text-align:left;overflow-wrap:anywhere;",
        )
      }>` +
      (dateInHeading
        ? `<p style="margin:0 0 10px;font-family:Arial,sans-serif;font-weight:700;font-size:11px;line-height:1.35;letter-spacing:.1em;text-transform:uppercase">${
          escapeEmailHtml(when)
        }</p>`
        : "") +
      `<h1 class="festapp-composition-title" style="margin:0 0 12px;font-family:Georgia,'Times New Roman',serif;font-weight:700;font-size:34px;line-height:1.12;letter-spacing:-.03em">${
        escapeEmailHtml(heading)
      }</h1>` +
      `<p style="margin:0;font:16px/1.55 Arial,sans-serif">${
        escapeEmailHtml(summary)
      }</p></td></tr>` +
      (options.leadImageHtml
        ? `<tr><td>${options.leadImageHtml}</td></tr>`
        : "") +
      `<tr><td ${
        compositionColor(
          "body",
          surfaces.body,
          "padding:25px 23px 32px;font:15px/1.7 Arial,sans-serif;overflow-wrap:anywhere;",
        )
      }>` +
      (factsFirst
        ? factBlock + intro.map(paragraph).join("")
        : intro.map(paragraph).join("") + factBlock) +
      (note ? paragraph(note) : "") +
      button + "</td></tr>",
    footer: renderCompositionFooter(
      profile.name,
      options.contact,
      options.footerLinks ?? [],
      surfaces,
    ) +
      "</table></div></div>",
    text: [
      profile.textName,
      heading,
      summary,
      ...(!factsFirst
        ? [
          ...intro,
          ...textFacts,
        ]
        : [
          ...textFacts,
          ...intro,
        ]),
      note,
    ].filter(Boolean).join("\n\n"),
  };
}
