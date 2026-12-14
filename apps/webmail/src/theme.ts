const color = /^#[0-9a-f]{6}$/i;

export type MailColorMode = 'light' | 'dark' | 'auto';

export function readMailColorMode(value: unknown): MailColorMode | undefined {
  return value === 'light' || value === 'dark' || value === 'auto' ? value : undefined;
}

function luminance(background: string) {
  const [red, green, blue] = background.slice(1).match(/../g)!.map((pair) => {
    const channel = parseInt(pair, 16) / 255;
    return channel <= 0.04045 ? channel / 12.92 : ((channel + 0.055) / 1.055) ** 2.4;
  });
  return 0.2126 * red + 0.7152 * green + 0.0722 * blue;
}

export function readMailPalette(palette: unknown) {
  if (!palette || typeof palette !== 'object') return null;
  const { primary, accent, tint, focus, background } = palette as Record<string, unknown>;
  if (typeof primary !== 'string' || typeof accent !== 'string' || typeof tint !== 'string' || typeof focus !== 'string' ||
      ![primary, accent, tint, focus].every((seed) => color.test(seed))) return null;
  return { primary, accent, tint, focus, ...(typeof background === 'string' && color.test(background) ? { background } : {}) };
}

export function mailTheme(palette: unknown): Record<string, string> | null {
  const colors = readMailPalette(palette);
  if (!colors) return null;
  const { primary, accent, tint, focus, background } = colors;
  const primaryLuminance = luminance(primary);
  const darkInk = 'light-dark(CanvasText, Canvas)';
  const lightInk = 'light-dark(Canvas, CanvasText)';
  const lightPrimary = primaryLuminance > 0.179;
  const visibleFocus = luminance(focus) <= 0.2 ? focus : primaryLuminance <= 0.2 ? primary : 'CanvasText';
  return {
    '--mail-primary': primary,
    '--mail-on-primary': lightPrimary ? darkInk : lightInk,
    '--mail-hover-shade': lightPrimary ? lightInk : darkInk,
    '--mail-link': `light-dark(${lightPrimary ? 'CanvasText' : primary}, color-mix(in srgb, ${primary} 36%, CanvasText))`,
    '--mail-accent': accent,
    '--mail-tint': tint,
    '--mail-focus': focus,
    '--mail-visible-focus': `light-dark(${visibleFocus}, color-mix(in srgb, ${focus} 48%, CanvasText))`,
    '--mail-background': `light-dark(${background ?? 'Canvas'}, color-mix(in srgb, ${tint} 50%, Canvas))`,
  };
}
