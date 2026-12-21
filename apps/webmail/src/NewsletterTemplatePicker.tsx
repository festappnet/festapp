import type { JSONContent } from '@tiptap/react';
import { getLocale } from './paraglide/runtime.js';

type Seed = {
  id: string;
  document: JSONContent;
  body: string;
  subject: string;
  style: 'digest' | 'feature' | 'bulletin';
};

type Example = {
  style: 'feature' | 'digest';
  name: string;
  subject: string;
  title: string;
  date: string;
  intro: string;
  details: string[];
  action: string;
};

const examples: Record<'cs' | 'en', Example[]> = {
  cs: [
    {
      style: 'feature', name: 'Pozvánka na koncert', subject: 'V pátek hrajeme v Malém sále',
      title: 'Jazz z první řady', date: '18. června · 19.30 · Malý sál',
      intro: 'V pátek postavíme pódium doprostřed sálu. Usaďte se na dosah klavíru a poslechněte si naše nové trio.',
      details: ['Dveře otevřeme v 19 hodin. Po koncertě si s námi můžete zahrát, tak vezměte nástroj s sebou.'],
      action: 'Chcete podržet místo? Napište nám, kolik vás přijde.',
    },
    {
      style: 'digest', name: 'Víkendový program', subject: 'Víkend na pasece od páteční večeře po nedělní výlet',
      title: 'Víkend na pasece', date: '16.-18. dubna · Chata U Jedle',
      intro: 'V pátek v šest se sejdeme u společné večeře. V sobotu i v neděli vyrazíme ven rovnou po snídani.',
      details: ['Sobota v 9.00 · Po stopách zvěře', 'Neděle v 9.30 · K prameni potoka'],
      action: 'Hledáte spolujízdu? Odpovězte nám, odkud pojedete.',
    },
  ],
  en: [
    {
      style: 'feature', name: 'Concert invitation', subject: 'Join us at the Little Hall this Friday',
      title: 'Front row jazz', date: '18 June · 7:30 pm · Little Hall',
      intro: 'This Friday the stage moves to the middle of the hall. Take a seat by the piano and hear our new trio play.',
      details: ['Doors open at 7 pm. Bring an instrument and join us for a jam after the show.'],
      action: 'Want us to save you a seat? Reply with your party size.',
    },
    {
      style: 'digest', name: 'Weekend programme', subject: 'Your weekend at Pine Lodge, from Friday dinner to the Sunday walk',
      title: 'A woodland weekend', date: '16-18 April · Pine Lodge',
      intro: 'Join us for dinner at six on Friday. On Saturday and Sunday we’ll head out straight after breakfast.',
      details: ['Saturday at 9 am · Tracking wildlife', 'Sunday at 9:30 am · Walk to the spring'],
      action: 'Need a lift? Reply and tell us where you’re travelling from.',
    },
  ],
};

function seed(example: Example): Seed {
  const { style, subject, title, date, intro, details, action } = example;
  const blocks = [title, date, intro, ...details, action];
  const content: JSONContent[] = blocks.map((text, index) => ({
    ...(index === 0 ? { type: 'heading', attrs: { level: 2 } } : { type: 'paragraph' }),
    content: [{ type: 'text', text, ...(index === 1 || index === blocks.length - 1 ? { marks: [{ type: 'bold' }] } : {}) }],
  }));
  return { id: style, style, subject, body: blocks.join('\n\n'), document: { type: 'doc', content } };
}

export function NewsletterTemplatePicker({ selected, onChoose, disabled }: {
  selected?: string;
  onChoose: (seed: Seed) => void;
  disabled?: boolean;
}) {
  const locale = getLocale();
  return <div className="newsletter-picker">
    <div className="newsletter-picker-options">
      <span>{locale === 'cs' ? 'Fotografie jsou pouze v náhledu. V editoru můžete vložit vlastní.' :
        'Photos appear only in these previews. Add your own in the editor.'}</span>
      <button type="button" disabled={disabled} aria-pressed={selected === 'blank'} onClick={() => onChoose({
        id: 'blank', style: 'bulletin', subject: '', body: '', document: { type: 'doc', content: [{ type: 'paragraph' }] },
      })}>{locale === 'cs' ? 'Začít bez šablony' : 'Start blank'}</button>
    </div>
    <div className="newsletter-examples">
      {examples[locale].map((example) => (
        <button type="button" className="newsletter-example" key={example.style} data-template={example.style}
          disabled={disabled} aria-pressed={selected === example.style} onClick={() => onChoose(seed(example))}>
          <span className="newsletter-example-label">{example.name}
            {selected === example.style && <span aria-hidden="true">✓</span>}
          </span>
          <strong>{example.title}</strong>
          <span className="newsletter-example-date">{example.date}</span>
          <img alt="" src={example.style === 'feature' ? '/newsletter/concert.jpg' : '/newsletter/weekend.jpg'} />
          <span>{example.intro}</span>
          {example.style === 'digest' && example.details.map((line) => <span className="newsletter-example-time" key={line}>{line}</span>)}
          <span className="newsletter-example-action">{example.action}</span>
        </button>
      ))}
    </div>

  </div>;
}
