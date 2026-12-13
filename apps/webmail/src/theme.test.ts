import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { mailTheme, readMailPalette } from './theme';

const palette = { primary: '#2c677b', accent: '#e0b73b', tint: '#ba5d3f', focus: '#2a77a0', background: '#e3e2d3' };

test('uses only configured color roles with contrasting button text', () => {
  const dark = mailTheme(palette);
  assert.equal(dark?.['--mail-primary'], '#2c677b');
  assert.equal(dark?.['--mail-on-primary'], 'Canvas');
  assert.equal(dark?.['--mail-background'], '#e3e2d3');
  assert.equal(dark?.['--mail-visible-focus'], '#2a77a0');
  const light = mailTheme({ ...palette, primary: '#e0b73b' });
  assert.equal(light?.['--mail-on-primary'], 'CanvasText');
  assert.equal(light?.['--mail-hover-shade'], 'Canvas');
  assert.equal(mailTheme({ ...palette, focus: '#fff3ce' })?.['--mail-visible-focus'], palette.primary);
  assert.equal(mailTheme({ ...palette, primary: '#f5f1e7', focus: '#fff3ce' })?.['--mail-visible-focus'], 'CanvasText');
  assert.equal(mailTheme({ ...palette, primary: 'var(--from-input)' }), null);
  assert.deepEqual(readMailPalette({ ...palette, privateRole: 'example' }), palette);
});

test('mail chrome colors use configuration and system color roles', () => {
  const css = readFileSync(new URL('./web.css', import.meta.url), 'utf8');
  assert.doesNotMatch(css, /#[0-9a-f]{3,8}\b|\b(?:rgb|hsl)a?\(/i);
});
