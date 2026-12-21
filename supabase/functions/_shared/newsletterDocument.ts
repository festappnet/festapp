import { escapeEmailHtml } from "./emailActionLink.ts";

type Image = { url: string; alt: string };
type Mark =
  | { type: "bold" | "italic" | "strike" | "underline" }
  | { type: "link"; attrs: { href: string } };
type Node = {
  type: string;
  attrs?: Record<string, string | number>;
  text?: string;
  marks?: Mark[];
  content?: Node[];
};
export type NewsletterDocument = { type: "doc"; content: Node[] };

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
const controls = /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/u;

function record(value: unknown): value is Record<string, unknown> {
  return !!value && typeof value === "object" && !Array.isArray(value);
}

function normalizeMarks(input: unknown): Mark[] | null {
  if (!Array.isArray(input) || input.length > 5) return null;
  const marks: Mark[] = [];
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

type Fragment = { node: Node; html: string; text: string };

// Rebuild both the stored document and the email from the same closed set of
// nodes. Never interpolate editor-provided HTML, styles, or arbitrary attributes.
export function newsletterDocument(
  input: unknown,
  imageFrom: (url: unknown, alt: unknown) => Image | null,
  renderImage: (image: Image, width: number) => string,
  linkStyle: string,
) {
  const images: Image[] = [];
  let nodes = 0, hasText = false;
  function visit(
    value: unknown,
    allowed: string[],
    depth: number,
  ): Fragment | null {
    if (
      ++nodes > 512 || depth > 12 || !record(value) ||
      typeof value.type !== "string" || !allowed.includes(value.type)
    ) return null;
    const type = value.type;
    const attrs = value.attrs ?? {};
    if (!record(attrs)) return null;
    const node: Node = { type };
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
    const parts: Fragment[] = [];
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
