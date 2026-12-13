import {
  normalizeNewsletterDraft,
  renderNewsletter,
} from "../../supabase/functions/_shared/newsletterEmail.ts";
import {
  normalizeBuyerDraft,
  renderBuyerEmail,
} from "../../supabase/functions/_shared/buyerEmail.ts";

const output = Deno.args[0];
if (!output || Deno.args.length !== 1) {
  throw new Error(
    "Provide one output directory for the HTML and text examples",
  );
}

const context = {
  title: "Absolventský Velehrad",
  locale: "cs",
  organizer: "Absolventský Velehrad",
  from: "pozvanky@example.invalid",
  replyTo: "info@example.invalid",
  tone: "formal",
  wrapperHtml: null,
  privacyUrls: ["https://example.invalid/soukromi"],
};

const invitation = normalizeNewsletterDraft({
  subject: "Sejdeme se v září na Velehradě?",
  body:
    "V pátek začneme společnou večeří. V sobotu bude čas na rozhovory v malých skupinách i na procházku po okolí.",
  action: {
    label: "Přihlásit se na Velehrad",
    url: "https://example.invalid/form/velehrad",
  },
  composition: {
    kind: "invitation",
    occasionId: 31,
    heading: "Po letech zase u jednoho stolu",
    summary:
      "Přijeďte na víkend s lidmi, se kterými jste se potkávali při studiu.",
    when: "17.-19. září 2027",
    where: "Velehrad, nádvoří před bazilikou",
    note: "V přihlášce si můžete vybrat ubytování a stravu.",
  },
});
const information = normalizeNewsletterDraft({
  subject: "Co bude letos na Velehradě jinak",
  body:
    "Po společném úvodu si vyberete jednu ze tří menších skupin. Po obědě necháváme dvě hodiny volné pro setkání s přáteli.",
  action: {
    label: "Prohlédnout program",
    url: "https://example.invalid/velehrad/timetable",
  },
  composition: {
    kind: "information",
    occasionId: 31,
    heading: "Více času na rozhovory",
    summary: "Sobotní program jsme rozdělili do dvou kratších setkání.",
  },
});
const arrival = normalizeBuyerDraft({
  subject: "Příjezd na Velehrad - kde si vyzvednete klíče",
  body:
    "U hlavního vchodu nám řekněte jméno z přihlášky. Dostanete klíč od pokoje a program víkendu.",
  bodyFormat: "template",
  composition: {
    kind: "arrival",
    heading: "Nejdřív se zastavte u registrace",
    summary: "V pátek od 17 do 20 hodin vás čekáme u hlavního vchodu.",
    when: "V pátek od 17 do 20 hodin",
    where: "U hlavního vchodu",
  },
});
if (!invitation || !information || !arrival) {
  throw new Error("An example no longer matches the composition contract");
}

const unsubscribe = "https://example.invalid/odhlasit";
const recipient = "ukazka@example.invalid";
const examples = {
  pozvanka: renderNewsletter(invitation, context, recipient, unsubscribe),
  informace: renderNewsletter(information, context, recipient, unsubscribe),
  prijezd: renderBuyerEmail(arrival, context),
};

await Deno.mkdir(output, { recursive: true });
for (const [name, message] of Object.entries(examples)) {
  if (!message.text) throw new Error(`Missing plain text for ${name}`);
  await Promise.all([
    Deno.writeTextFile(`${output}/${name}.html`, message.html),
    Deno.writeTextFile(
      `${output}/${name}.txt`,
      `${message.subject}\n\n${message.text}\n`,
    ),
  ]);
}
