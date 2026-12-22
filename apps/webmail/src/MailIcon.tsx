const paths = {
  menu: 'M3 5h18M3 12h14M3 19h18',
  search: 'M17 10a7 7 0 1 1-14 0 7 7 0 1 1 14 0zm-2 5 6 6',
  sliders: 'M3 7h3m5 0h10M3 17h10m5 0h3M11 7a2.5 2.5 0 1 1-5 0 2.5 2.5 0 1 1 5 0m7 10a2.5 2.5 0 1 1-5 0 2.5 2.5 0 1 1 5 0',
  close: 'M6 6l12 12M18 6 6 18',
  compose: 'm4 15 12-12 5 5-12 12-6 1zM13 6l5 5',
  send: 'M3 3l18 9-18 9 2-9zM5 12h16',
  back: 'M20 12H4m7-7-7 7 7 7',
  apps: 'M4 4h6v6H4zM14 4h6v6h-6zM4 14h6v6H4zM14 14h6v6h-6z',
  newsletter: 'M4 4h13v13a3 3 0 0 0 3 3H7a3 3 0 0 1-3-3zm13 4h4v11a1 1 0 0 1-1 1M7 8h7m-7 4h7m-7 4h4',
  people: 'M15 20H3v-2a4 4 0 0 1 4-4h4a4 4 0 0 1 4 4zm-2-12a4 4 0 1 1-8 0 4 4 0 0 1 8 0zm5 6a4 4 0 0 1 3 4v2h-3M17 4a4 4 0 0 1 0 8',
  sendingHistory: 'M3 5h16M3 10h8M3 15h5M3 20h5M21 16a5 5 0 1 1-10 0 5 5 0 0 1 10 0Zm-5-3v3l2 1',
  archive: 'M3 4h18v5H3zM5 9v11h14V9m-9 4h4',
  inbox: 'M3 13 6 5h12l3 8v6H3zm0 0h5l2 3h4l2-3h5',
  trash: 'M3 6h18M9 6V3h6v3M5 6l1 15h12l1-15m-9 4v7m4-7v7',
  unread: 'M12 5H5a2 2 0 0 0-2 2v10a2 2 0 0 0 2 2h14a2 2 0 0 0 2-2v-6M3 7l9 6 4-3M22 5a3 3 0 1 1-6 0 3 3 0 1 1 6 0',
  star: 'm12 2 3 6.5 7 1-5 5 1.2 7L12 18l-6.2 3.5L7 14.5l-5-5 7-1z',
  more: 'M5 12h.1m6.9 0h.1m6.9 0h.1',
  spam: 'M8 3h8l5 5v8l-5 5H8l-5-5V8zM12 7v6m0 4h.01',
  reply: 'M10 6 3 12l7 6v-4c5 0 8 1 11 5-1-7-4-10-11-10z',
  replyAll: 'M8 6 2 12l6 6m5-12-6 6 6 6v-4c4 0 6 1 9 5-1-7-3-10-9-10z',
  forward: 'm14 6 7 6-7 6v-4c-5 0-8 1-11 5 1-7 4-10 11-10z',
  download: 'M12 3v12m-5-5 5 5 5-5M4 16v4h16v-4',
  calendar: 'M5 5h14a2 2 0 0 1 2 2v12a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2M7 3v4m10-4v4M3 10h18',
  attachment: 'm21 11-9 9a6 6 0 0 1-8.5-8.5l9-9a4 4 0 0 1 5.7 5.7l-9 9a2 2 0 0 1-2.8-2.8l8-8',
  chevron: 'm6 9 6 6 6-6',
};

export type MailIconName = keyof typeof paths;

export function MailIcon({ name, filled = false }: { name: MailIconName; filled?: boolean }) {
  return <svg aria-hidden="true" focusable="false" width="20" height="20" viewBox="0 0 24 24"
    fill={filled ? 'currentColor' : 'none'} stroke="currentColor" strokeWidth={name === 'more' ? 3.5 : 1.75}
    strokeLinecap="round" strokeLinejoin="round"><path d={paths[name]} /></svg>;
}
