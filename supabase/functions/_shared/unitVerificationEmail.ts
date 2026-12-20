import type { PreparedEmail } from "./emailDelivery.ts";

const escape = (value: unknown) => String(value ?? "").replace(/[&<>"']/g,
  (char) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[char]!);

export function unitVerificationEmail(recipient: string, data: Record<string, unknown>, sender: string): PreparedEmail {
  const url = new URL(String(data.review_url));
  if (url.protocol !== "https:" || url.username || url.password || !/^\/organizationEdit\/\d+$/.test(url.pathname) || url.search || url.hash) {
    throw new Error("invalid_verification_review_url");
  }
  return {
    from: `Festapp <${sender}>`, to: recipient, replyTo: sender,
    subject: "Žádost o ověření pořadatele",
    html: `<h2>Nová žádost o ověření pořadatele</h2><p>Platforma: ${escape(data.app_name)}</p><p>Právní název: ${escape(data.legal_name)}</p><p>IČO / registrační číslo: ${escape(data.registration_number)}</p><p><a href="${escape(url.href)}">Otevřít žádosti o ověření</a></p><p>Po přihlášení zkontrolujte údaje a oprávnění zástupce. Načtení z ARES samo o sobě neznamená ověření pořadatele.</p>`,
    attachments: [],
  };
}

export function unitVerificationApprovedEmail(
  recipient: string,
  data: Record<string, unknown>,
  sender: string,
): PreparedEmail {
  const english = data.lang === "en";
  const subject = english ? "Organizer verification approved" : "Ověření pořadatele schváleno";
  const message = english
    ? "We verified the organizer’s details."
    : "Údaje pořadatele jsme ověřili.";
  const platform = english ? "Platform" : "Platforma";
  const legalName = english ? "Legal name" : "Právní název";
  const registration = english ? "Registration number" : "IČO / registrační číslo";

  return {
    from: `Festapp <${sender}>`, to: recipient, replyTo: sender,
    subject,
    html: `<h2>${subject}</h2><p>${message}</p><p>${platform}: ${escape(data.app_name)}</p><p>${legalName}: ${escape(data.legal_name)}</p><p>${registration}: ${escape(data.registration_number)}</p>`,
    attachments: [],
  };
}

const senderVerifiedCopy: Record<string, [string, string]> = {
  cs: ["Odesílací adresa je ověřena", "Adresu {} můžete vybrat v nastavení odesílatelů Festappu. Záznamy TXT a CNAME ponechte v DNS."],
  de: ["Absenderadresse bestätigt", "Sie können {} in den Absendereinstellungen von Festapp auswählen. Lassen Sie die TXT- und CNAME-Einträge im DNS bestehen."],
  en: ["Sender address verified", "You can select {} in your Festapp sender settings. Keep the TXT and CNAME records in your DNS."],
  es: ["Dirección del remitente verificada", "Ya puedes seleccionar {} en la configuración de remitentes de Festapp. Conserva los registros TXT y CNAME en el DNS."],
  pl: ["Adres nadawcy zweryfikowany", "Adres {} można wybrać w ustawieniach nadawców w Festapp. Pozostaw rekordy TXT i CNAME w DNS."],
  sk: ["Adresa odosielateľa je overená", "Adresu {} môžete vybrať v nastaveniach odosielateľov Festappu. Záznamy TXT a CNAME ponechajte v DNS."],
  uk: ["Адресу відправника підтверджено", "Адресу {} можна вибрати в налаштуваннях відправників Festapp. Залиште записи TXT і CNAME у DNS."],
};

export function organizerSenderVerifiedEmail(
  recipient: string,
  data: Record<string, unknown>,
  sender: string,
): PreparedEmail {
  const lang = String(data.lang ?? "");
  const [subject, message] = Object.hasOwn(senderVerifiedCopy, lang)
    ? senderVerifiedCopy[lang]
    : senderVerifiedCopy.cs;
  const [before, after] = message.split("{}");
  return {
    from: `Festapp <${sender}>`, to: recipient, replyTo: sender,
    subject,
    html: `<h2>${subject}</h2><p>${before}<strong>${escape(data.address)}</strong>${after}</p>`,
    attachments: [],
  };
}
