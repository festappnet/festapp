const color = /^#[0-9a-f]{6}$/i;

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
  const onPrimary = primaryLuminance > 0.179 ? 'CanvasText' : 'Canvas';
  const visibleFocus = luminance(focus) <= 0.2 ? focus : primaryLuminance <= 0.2 ? primary : 'CanvasText';
  return {
    '--mail-primary': primary,
    '--mail-on-primary': onPrimary,
    '--mail-hover-shade': onPrimary === 'Canvas' ? 'CanvasText' : 'Canvas',
    '--mail-link': onPrimary === 'Canvas' ? primary : 'CanvasText',
    '--mail-accent': accent,
    '--mail-tint': tint,
    '--mail-focus': focus,
    '--mail-visible-focus': visibleFocus,
    ...(background ? { '--mail-background': background } : {}),
  };
}
