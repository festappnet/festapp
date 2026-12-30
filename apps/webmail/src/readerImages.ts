const raster = /^data:image\/(?:png|jpeg|gif|webp|avif);base64,[a-z0-9+/=\s]+$/i;

export function contentIdHeader(value: string) {
  return value.trim().replace(/^<|>$/g, '');
}

export function contentId(value: string) {
  let id = value.trim();
  try { id = decodeURIComponent(id); } catch { /* Literal percent sign in a Content-ID. */ }
  return contentIdHeader(id);
}

export function readerImage(source: string, images: ReadonlyMap<string, string>) {
  if (/^cid:/i.test(source)) {
    const local = images.get(contentId(source.slice(4)));
    return local && raster.test(local) ? { local } : null;
  }
  if (raster.test(source)) return { local: source };
  const remote = remoteImageUrl(source);
  return remote ? { remote } : null;
}

export function remoteImageUrl(source: string) {
  if (!/^https:\/\//i.test(source)) return null;
  try {
    const url = new URL(source);
    if (!url.username && !url.password && !url.port) return url.href;
  } catch { /* Invalid image URL. */ }
  return null;
}
