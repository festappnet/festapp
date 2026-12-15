import assert from 'node:assert/strict';
import { test } from 'node:test';
import { allowsReaderDeclaration, hasReaderPalette, readerMedia } from './readerStyles';

test('mail preserves responsive layout, typography, table spacing and local gradients', () => {
  for (const [property, value] of [
    ['font-family', '"Times New Roman", serif'], ['font-weight', '700'], ['display', 'none'],
    ['width', 'min(600px, calc(100% - 24px))'], ['border-collapse', 'collapse'],
    ['padding-inline-start', '12px'], ['border-bottom-width', '2px'], ['border-top-left-radius', '6px'],
    ['background-image', 'linear-gradient(90deg, rgb(50, 90, 60), #ffffff)'],
  ]) assert.equal(allowsReaderDeclaration(property, value), true, property);
});

test('mail excludes outside resources and declarations that escape the message layout', () => {
  for (const [property, value] of [
    ['background-image', 'url("https://example.test/background.png")'],
    ['background-image', 'image-set("banner.png" 1x)'], ['color', 'var(--reader-ink)'],
    ['position', 'fixed'], ['animation-name', 'flash'], ['--link', 'black'],
  ]) assert.equal(allowsReaderDeclaration(property, value), false, property);
});

test('forced appearance overrides the OS while keeping responsive conditions', () => {
  const query = 'screen and (prefers-color-scheme: dark) and (max-width: 600px)';
  assert.equal(readerMedia(query, 'light dark'), query);
  assert.equal(readerMedia(query, 'dark'), 'screen and (min-width: 0px) and (max-width: 600px)');
  assert.equal(readerMedia(query, 'light'), 'screen and (max-width: -1px) and (max-width: 600px)');
  assert.equal(allowsReaderDeclaration('color', 'light-dark(black, white)'), true);
});

test('layout and quote borders alone do not request the sender palette', () => {
  const palette = (declarations: Record<string, string>) => hasReaderPalette({
    getPropertyValue: (property) => declarations[property] ?? '',
  });
  assert.equal(palette({
    'font-family': 'Arial', margin: '0px', 'border-left-color': '#ccc',
    color: 'inherit', 'background-color': 'transparent', 'background-image': 'none',
  }), false);
  assert.equal(palette({ color: 'rgb(0, 0, 0)' }), true);
  assert.equal(palette({ 'background-color': '#fff' }), true);
  assert.equal(palette({ 'background-image': 'linear-gradient(white, black)' }), true);
});
