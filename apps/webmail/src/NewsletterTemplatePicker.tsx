import type { JSONContent } from '@tiptap/react';
import { m } from './paraglide/messages.js';
import { getLocale } from './paraglide/runtime.js';

export type NewsletterTemplate = {
  id: 'feature' | 'digest' | 'blank';
  document: JSONContent;
  body: string;
  subject: string;
  photo?: { path: string; alt: string };
};

type Block = { title: string; details: string; description: string };
type Example = {
  name: string;
  subject: string;
  title: string;
  intro: string;
  photoAlt: string;
  blocks: Block[];
  closing: string;
};

const examples: Record<'cs' | 'en', Record<'feature' | 'digest', Example>> = {
  cs: {
    feature: {
      name: 'Pozvánka na setkání',
      subject: 'Podzimní setkání v klášteře',
      title: 'Víkend pro setkání a rozhovory',
      intro: 'Na první říjnový víkend vás zveme do kláštera v Novém Dvoře. Čeká nás společný stůl, procházka do okolí a čas na rozhovory.',
      photoAlt: 'Přátelé u společného stolu na nádvoří',
      blocks: [{
        title: 'Kdy a kde',
        details: '2. až 4. října · Klášter v Novém Dvoře',
        description: 'Začínáme v pátek v 18.00 večeří. V neděli se rozloučíme po obědě. Přijet můžete i jen na sobotu.',
      }, {
        title: 'Přihlášení',
        details: 'Do 24. září',
        description: 'Pokud se chcete přidat, odpovězte na tento e-mail. Do odpovědi připište, jestli potřebujete ubytování.',
      }],
      closing: 'Těšíme se na společný víkend!',
    },
    digest: {
      name: 'Přehled nadcházejících akcí',
      subject: 'Co nás čeká na podzim',
      title: 'Potkáme se na podzim',
      intro: 'Zveme vás na tři setkání v příštích týdnech. Vyberte si, co se vám hodí, a vezměte s sebou přátele.',
      photoAlt: 'Návštěvníci přicházejí na večerní setkání',
      blocks: [{
        title: 'Večer nad knihou',
        details: '17. září · 19.00 · Brno',
        description: 'Přineste knihu, ke které se rádi vracíte. Každý bude mít chvíli na představení a společnou debatu.',
      }, {
        title: 'Dobrovolnická sobota',
        details: '10. října · 9.30 · Olomouc',
        description: 'Pomůžeme zazimovat komunitní zahradu. Pracovní rukavice a oběd zajistíme.',
      }, {
        title: 'Adventní zastavení',
        details: '28. listopadu · 15.00 · Praha',
        description: 'Odpoledne v klidu s krátkým zamyšlením, hudbou a čajem. Přijít můžete kdykoliv do 17.00.',
      }],
      closing: 'Máte dotaz k některé akci? Odpovězte na tento e-mail.',
    },
  },
  en: {
    feature: {
      name: 'Gathering invitation',
      subject: 'An autumn gathering at the abbey',
      title: 'A weekend to catch up',
      intro: 'Join us at New Court Abbey on the first weekend of October for a shared meal, a walk and time to talk.',
      photoAlt: 'Friends around a shared table in the courtyard',
      blocks: [{
        title: 'When and where',
        details: '2 to 4 October · New Court Abbey',
        description: 'We start with dinner at 6 pm on Friday and finish after Sunday lunch. You can also join us just for Saturday.',
      }, {
        title: 'How to join',
        details: 'By 24 September',
        description: 'Reply to this email to reserve a place. Let us know if you need somewhere to stay.',
      }],
      closing: 'We look forward to seeing you there!',
    },
    digest: {
      name: 'Upcoming events digest',
      subject: 'What’s coming up this autumn',
      title: 'See you this autumn',
      intro: 'Join us at three gatherings over the coming weeks. Pick the dates that suit you and bring a friend.',
      photoAlt: 'Guests arriving for an evening gathering',
      blocks: [{
        title: 'Book night',
        details: '17 September · 7 pm · Brno',
        description: 'Bring a book you keep coming back to and tell us what makes it worth rereading.',
      }, {
        title: 'Volunteer Saturday',
        details: '10 October · 9:30 am · Olomouc',
        description: 'Help us get the community garden ready for winter. We’ll provide gloves and lunch.',
      }, {
        title: 'An Advent pause',
        details: '28 November · 3 pm · Prague',
        description: 'An afternoon of reflection, music and tea. Drop in any time before 5 pm.',
      }],
      closing: 'Questions about an event? Just reply to this email.',
    },
  },
};

const photoPaths = { feature: '/newsletter/gathering.jpg', digest: '/newsletter/events.jpg' };

function seed(id: 'feature' | 'digest', example: Example): NewsletterTemplate {
  function block(text: string, level?: number, bold = false): JSONContent {
    return {
      ...(level ? { type: 'heading', attrs: { level } } : { type: 'paragraph' }),
      content: [{ type: 'text', text, ...(bold && { marks: [{ type: 'bold' }] }) }],
    };
  }
  const content = [
    block(example.title, 1),
    block(example.intro),
    ...example.blocks.flatMap(({ title, details, description }) => [
      { type: 'horizontalRule' }, block(title, 2), block(details, undefined, true), block(description),
    ]),
    block(example.closing),
  ];
  return {
    id, subject: example.subject, document: { type: 'doc', content },
    body: content.flatMap((node) => node.content?.map(({ text }) => text ?? '') ?? []).join('\n\n'),
    photo: { path: photoPaths[id], alt: example.photoAlt },
  };
}

export function NewsletterTemplatePicker({ selected, onChoose, disabled }: {
  selected?: string;
  onChoose: (seed: NewsletterTemplate) => void;
  disabled?: boolean;
}) {
  const locale = getLocale();
  return <div className="newsletter-picker">
    <div className="newsletter-picker-options">
      <button type="button" disabled={disabled} aria-pressed={selected === 'blank'} onClick={() => onChoose({
        id: 'blank', subject: '', body: '', document: { type: 'doc', content: [{ type: 'paragraph' }] },
      })}>{m.newsletterStartBlank()}</button>
    </div>
    <div className="newsletter-examples">
      {(['feature', 'digest'] as const).map((id) => {
        const example = examples[locale][id];
        return <button type="button" className="newsletter-example" key={id} data-template={id}
          disabled={disabled} aria-label={example.name} aria-pressed={selected === id} onClick={() => onChoose(seed(id, example))}>
          <span className="newsletter-example-label">{example.name}
            {selected === id && <span aria-hidden="true">✓</span>}
          </span>
          <img alt="" src={photoPaths[id]} />
          <span className="newsletter-example-body">
            <strong>{example.title}</strong>
            <span>{example.intro}</span>
            {example.blocks.map(({ title, details }) => <span className="newsletter-example-event" key={title}>
              <b>{title}</b><span>{details}</span>
            </span>)}
          </span>
        </button>;
      })}
    </div>
  </div>;
}
