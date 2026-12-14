import { useEffect, useRef } from 'react';

// Separate destinations, so users can reach every section by Tab or by touch.
export function SettingsNav<T extends string>({ title, context, sections, value, select, disabled }: {
  title: string; context: string; sections: readonly (readonly [T, string])[];
  value: T; select: (next: T) => void; disabled?: boolean;
}) {
  const titleRef = useRef<HTMLHeadingElement>(null);
  useEffect(() => {
    titleRef.current?.focus({ preventScroll: true });
    titleRef.current?.closest('.workspace')?.scrollTo(0, 0);
  }, []);
  return <header className="settings-header">
    <h1 tabIndex={-1} ref={titleRef}>{title}</h1>
    <p>{context}</p>
    {sections.length > 1 && <nav aria-label={title}>
      {sections.map(([key, label]) => <button key={key} type="button" disabled={disabled}
        aria-current={value === key ? 'page' : undefined} onClick={() => select(key)}>{label}</button>)}
    </nav>}
  </header>;
}
