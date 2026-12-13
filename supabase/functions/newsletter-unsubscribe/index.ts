import { supabaseAdmin } from "../_shared/supabaseUtil.ts";

const headers = {
  "Cache-Control": "no-store",
  "Content-Security-Policy":
    "default-src 'none'; form-action 'self'; frame-ancestors 'none'; base-uri 'none'",
  "Content-Type": "text/html; charset=utf-8",
  "Referrer-Policy": "no-referrer",
  "X-Robots-Tag": "noindex, nofollow",
};
const labels: Record<string, [string, string, string, string]> = {
  en: [
    "Unsubscribe from this organizer’s newsletter",
    "Unsubscribe",
    "Unsubscribed",
    "Subscription link unavailable.",
  ],
  cs: [
    "Odhlášení z newsletteru pořadatele",
    "Odhlásit odběr",
    "Odběr byl odhlášen",
    "Odkaz k odhlášení není dostupný.",
  ],
  sk: [
    "Odhlásenie z newslettera organizátora",
    "Odhlásiť odber",
    "Odber bol odhlásený",
    "Odkaz na odhlásenie nie je dostupný.",
  ],
  de: [
    "Vom Newsletter abmelden",
    "Abmelden",
    "Abgemeldet",
    "Abmeldelink nicht verfügbar.",
  ],
  es: [
    "Cancelar la suscripción al boletín",
    "Cancelar suscripción",
    "Suscripción cancelada",
    "El enlace para cancelar la suscripción no está disponible.",
  ],
  pl: [
    "Zrezygnuj z newslettera organizatora",
    "Anuluj subskrypcję",
    "Subskrypcja anulowana",
    "Link do anulowania subskrypcji jest niedostępny.",
  ],
  uk: [
    "Відписка від розсилки організатора",
    "Відписатися",
    "Підписку скасовано",
    "Посилання для відписки недоступне.",
  ],
};
const activityLabels: Record<string, [string, string, string]> = {
  en: ["Newsletter activity tracking", "Disable tracking", "Tracking disabled"],
  cs: [
    "Měření aktivity u newsletteru",
    "Vypnout měření",
    "Měření bylo vypnuto",
  ],
  sk: [
    "Meranie aktivity v newsletteri",
    "Vypnúť meranie",
    "Meranie bolo vypnuté",
  ],
  de: [
    "Aktivitätsmessung im Newsletter",
    "Messung deaktivieren",
    "Messung deaktiviert",
  ],
  es: [
    "Seguimiento de actividad del boletín",
    "Desactivar el seguimiento",
    "Seguimiento desactivado",
  ],
  pl: [
    "Pomiar aktywności w newsletterze",
    "Wyłącz pomiar",
    "Pomiar został wyłączony",
  ],
  uk: [
    "Відстеження активності в розсилці",
    "Вимкнути відстеження",
    "Відстеження вимкнено",
  ],
};
Deno.serve(async (req) => {
  const url = new URL(req.url);
  const requested = url.searchParams.get("lang") ?? "en";
  const lang = Object.hasOwn(labels, requested) ? requested : "en";
  // Keep the older URLs valid for messages that already went out.
  const activity = url.searchParams.get("scope") === "activity";
  const [title, button, done] = activity ? activityLabels[lang] : labels[lang];
  const unavailable = labels[lang][3];
  const field = activity ? "Activity-Opt-Out" : "List-Unsubscribe";
  const page = (status: number, body: string) =>
    new Response(
      `<!doctype html><html lang="${lang}"><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>Newsletter</title><main>${body}</main></html>`,
      { status, headers },
    );
  if (!url.pathname.endsWith("/newsletter-unsubscribe")) {
    return page(404, `<p>${unavailable}</p>`);
  }
  const token = req.headers.get("X-Festapp-Newsletter-Token") ??
    url.searchParams.get("token");
  if (!token || !/^[0-9a-f]{64}$/.test(token)) {
    return page(404, `<p>${unavailable}</p>`);
  }
  if (req.method === "GET") {
    return page(
      200,
      `<h1>${title}</h1><form method="post"><button name="${field}" value="One-Click">${button}</button></form>`,
    );
  }
  if (req.method !== "POST") return page(405, "<p>Method unavailable.</p>");
  const type = req.headers.get("content-type") ?? "";
  if (
    !/^(application\/x-www-form-urlencoded|multipart\/form-data)(?:\s*;|$)/i
      .test(type)
  ) {
    return page(400, "<p>Invalid unsubscribe request.</p>");
  }
  const reader = req.body?.pipeThrough(new TextDecoderStream()).getReader();
  let body = "";
  if (!reader) return page(400, "<p>Invalid unsubscribe request.</p>");
  try {
    for (;;) {
      const entry = await reader.read();
      if (entry.done) break;
      body += entry.value;
      if (body.length > 4096) {
        await reader.cancel();
        return page(400, "<p>Invalid unsubscribe request.</p>");
      }
    }
    const form = await new Response(body, { headers: { "Content-Type": type } })
      .formData();
    if (form.get(field) !== "One-Click") {
      return page(400, "<p>Invalid unsubscribe request.</p>");
    }
    const { error } = await supabaseAdmin.rpc(
      activity ? "withdraw_newsletter_activity" : "withdraw_newsletter_consent",
      {
        p_token: token,
      },
    );
    if (error) return page(503, "<p>Please try again later.</p>");
    return page(200, `<h1>${done}</h1>`);
  } catch {
    return page(503, "<p>Please try again later.</p>");
  }
});
