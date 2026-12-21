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
      name: 'Pozvánka na přednášku',
      subject: 'Jak vzniká město: přednáška a debata',
      title: 'Jak vzniká město',
      intro: 'Co rozhoduje o tom, jestli se na náměstí zastavíme, nebo jím jen projdeme? Na příkladech z Brna si ukážeme, jak veřejný prostor ovlivňuje každodenní život.',
      photoAlt: 'Pult s knihou o architektuře a mikrofonem v prázdném sále',
      blocks: [{
        title: 'Kdy a kde',
        details: '15. října · 18.00 · přednáškový sál v Brně',
        description: 'Sál otevřeme v 17.30. Po přednášce bude čas na dotazy a společnou debatu.',
      }, {
        title: 'Rezervace místa',
        details: 'Do 12. října',
        description: 'Pro rezervaci odpovězte na tento e-mail a napište počet míst.',
      }],
      closing: 'Těšíme se na vaše otázky!',
    },
    digest: {
      name: 'Přehled akcí',
      subject: 'Pozvánky na nadcházející akce',
      title: 'Co nás čeká',
      intro: 'Vybrali jsme tři akce na příští týdny. Podívejte se na termíny a vyberte si, co vás zajímá.',
      photoAlt: 'Otevřený plánovač a pero na dřevěném stole',
      blocks: [{
        title: 'Dílna knižní vazby',
        details: '12. září · 15.00 · komunitní centrum',
        description: 'Naučíte se svázat vlastní zápisník. Materiál i pomůcky budou připravené.',
      }, {
        title: 'Procházka za architekturou',
        details: '19. září · 10.00 · sraz u radnice',
        description: 'Společně projdeme centrum a zastavíme se u staveb, které běžně míjíme.',
      }, {
        title: 'Komorní koncert',
        details: '26. září · 18.00 · malý sál',
        description: 'Smyčcové trio zahraje krátký večerní program. Sál se otevře půl hodiny před začátkem.',
      }],
      closing: 'Máte dotaz k některé akci? Odpovězte na tento e-mail.',
    },
  },
  en: {
    feature: {
      name: 'Talk invitation',
      subject: 'How cities take shape: a talk and discussion',
      title: 'How cities take shape',
      intro: 'What makes us stop in a town square instead of walking straight through? Explore how public spaces shape daily life through examples from Brno.',
      photoAlt: 'A lectern with an architecture book and microphone in an empty hall',
      blocks: [{
        title: 'When and where',
        details: '15 October · 6 pm · Lecture hall in Brno',
        description: 'Doors open at 5:30 pm. Stay for questions and a discussion after the talk.',
      }, {
        title: 'Reserve a seat',
        details: 'By 12 October',
        description: 'Reply to this email with the number of seats you would like to reserve.',
      }],
      closing: 'We look forward to your questions!',
    },
    digest: {
      name: 'Events digest',
      subject: 'Invitations to upcoming events',
      title: 'What’s coming up',
      intro: 'We’ve picked three events for the next few weeks. Check the dates and choose what interests you.',
      photoAlt: 'An open planner and pen on a wooden desk',
      blocks: [{
        title: 'Bookbinding workshop',
        details: '12 September · 3 pm · Community centre',
        description: 'Learn to bind your own notebook. We’ll provide the materials and tools.',
      }, {
        title: 'Architecture walk',
        details: '19 September · 10 am · Meet at the town hall',
        description: 'Explore the town centre and discover the stories behind buildings we usually walk past.',
      }, {
        title: 'Chamber concert',
        details: '26 September · 6 pm · Small hall',
        description: 'A string trio will play a short evening programme. Doors open half an hour before the concert.',
      }],
      closing: 'Questions about an event? Just reply to this email.',
    },
  },
};

const photoPaths = { feature: '/newsletter/lecture.jpg', digest: '/newsletter/events-digest.jpg' };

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
