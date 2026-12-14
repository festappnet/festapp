import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { mailTheme, readMailColorMode, readMailPalette } from './theme';

const palette = { primary: '#2c677b', accent: '#e0b73b', tint: '#ba5d3f', focus: '#2a77a0', background: '#e3e2d3' };

test('uses only configured color roles with contrasting button text', () => {
  const dark = mailTheme(palette);
  assert.equal(dark?.['--mail-primary'], '#2c677b');
  assert.equal(dark?.['--mail-on-primary'], 'light-dark(Canvas, CanvasText)');
  assert.match(dark?.['--mail-background'] ?? '', /^light-dark\(#e3e2d3, .*#ba5d3f/);
  assert.match(dark?.['--mail-visible-focus'] ?? '', /^light-dark\(#2a77a0,/);
  const light = mailTheme({ ...palette, primary: '#e0b73b' });
  assert.equal(light?.['--mail-on-primary'], 'light-dark(CanvasText, Canvas)');
  assert.equal(light?.['--mail-hover-shade'], 'light-dark(Canvas, CanvasText)');
  assert.match(mailTheme({ ...palette, focus: '#fff3ce' })?.['--mail-visible-focus'] ?? '', /^light-dark\(#2c677b,/);
  assert.match(mailTheme({ ...palette, primary: '#f5f1e7', focus: '#fff3ce' })?.['--mail-visible-focus'] ?? '', /^light-dark\(CanvasText,/);
  assert.equal(mailTheme({ ...palette, primary: 'var(--from-input)' }), null);
  assert.deepEqual(readMailPalette({ ...palette, privateRole: 'example' }), palette);
});

test('only accepts Festapp color preferences', () => {
  assert.deepEqual(['light', 'dark', 'auto', null, 'light dark', {}].map(readMailColorMode),
    ['light', 'dark', 'auto', undefined, undefined, undefined]);
});

test('mail chrome colors use configuration and system color roles', () => {
  const css = readFileSync(new URL('./web.css', import.meta.url), 'utf8');
  assert.doesNotMatch(css, /#[0-9a-f]{3,8}\b|\b(?:rgb|hsl)a?\(/i);
});
