// The reader lives in its own document. Let the browser parse declarations and
// expand shorthands, then keep presentation properties with no external resources.
const presentation = new Set([
  'color', 'background-color', 'background-image', 'background-position', 'background-size',
  'background-repeat', 'background-origin', 'background-clip', 'opacity', 'visibility',
  'font-family', 'font-size', 'font-style', 'font-weight', 'font-variant', 'font-stretch',
  'line-height', 'letter-spacing', 'word-spacing', 'text-align', 'text-indent', 'text-transform',
  'text-decoration', 'text-decoration-line', 'text-decoration-style', 'text-decoration-color',
  'text-decoration-thickness', 'text-shadow', 'vertical-align', 'white-space', 'white-space-collapse',
  'text-wrap-mode', 'text-wrap-style', 'word-break', 'overflow-wrap', 'hyphens', 'direction',
  'display', 'box-sizing', 'box-shadow', 'float', 'clear', 'overflow', 'overflow-x', 'overflow-y',
  'width', 'min-width', 'max-width', 'height', 'min-height', 'max-height', 'aspect-ratio',
  'table-layout', 'border-collapse', 'border-spacing', 'empty-cells', 'caption-side',
  'list-style-type', 'list-style-position', 'object-fit', 'object-position',
  'flex-direction', 'flex-wrap', 'flex-grow', 'flex-shrink', 'flex-basis', 'order',
  'justify-content', 'align-items', 'align-self', 'align-content', 'row-gap', 'column-gap',
]);
const spacing = /^(margin|padding)(-(top|right|bottom|left|inline|block)(-start|-end)?)?$/;
const border = /^border(-(top|right|bottom|left))?-(color|style|width)$/;
const radius = /^border(-(top|bottom)-(left|right))?-radius$/;
const functions = new Set([
  'rgb', 'rgba', 'hsl', 'hsla', 'hwb', 'lab', 'lch', 'oklab', 'oklch', 'color', 'color-mix',
  'light-dark', 'calc', 'min', 'max', 'clamp', 'linear-gradient', 'radial-gradient',
  'repeating-linear-gradient', 'repeating-radial-gradient',
]);

// CSSOM normalizes escaped function names. Only functions needed for colors,
// gradients and responsive lengths belong here. In particular no url() or var().
export function allowsReaderDeclaration(property: string, value: string) {
  if (!presentation.has(property) && !spacing.test(property) && !border.test(property) && !radius.test(property)) return false;
  if (/[\\<>]/.test(value)) return false;
  for (const match of value.matchAll(/([\w-]+)\(/g)) {
    if (!functions.has(match[1].toLowerCase())) return false;
  }
  return true;
}

export function filterReaderStyle(style: CSSStyleDeclaration) {
  for (const property of Array.from(style)) {
    if (!allowsReaderDeclaration(property, style.getPropertyValue(property))) style.removeProperty(property);
  }
}

export type ReaderScheme = 'light' | 'dark' | 'light dark';

// Same-origin frames can evaluate prefers-color-scheme against the OS even
// when the user explicitly chose the opposite appearance in Mail. Keep the
// rest of each media query live, particularly viewport and print conditions.
export function readerMedia(query: string, scheme: ReaderScheme) {
  if (scheme === 'light dark') return query;
  return query.replace(/\(\s*prefers-color-scheme\s*:\s*(dark|light)\s*\)/gi,
    (_, mode: string) => mode.toLowerCase() === scheme ? '(min-width: 0px)' : '(max-width: -1px)');
}

function readerRules(rules: CSSRuleList, scheme: ReaderScheme): string {
  const result: string[] = [];
  for (const rule of Array.from(rules)) {
    if (rule instanceof CSSStyleRule) {
      filterReaderStyle(rule.style);
      if (rule.style.length) result.push(`${rule.selectorText}{${rule.style.cssText}}`);
    } else if (rule instanceof CSSMediaRule) {
      result.push(`@media ${readerMedia(rule.conditionText, scheme)}{${readerRules(rule.cssRules, scheme)}}`);
    }
  }
  return result.join('\n');
}

export function readerStylesheet(source: string, scheme: ReaderScheme) {
  // Constructed sheets ignore imports and never load resources into the app.
  if (typeof CSSStyleSheet === 'undefined' || !CSSStyleSheet.prototype.replaceSync) return '';
  const sheet = new CSSStyleSheet();
  sheet.replaceSync(source);
  // A stylesheet is raw text when the sanitized document is serialized to srcDoc.
  return readerRules(sheet.cssRules, scheme).replaceAll('<', '\\3c ');
}
