import assert from 'node:assert/strict';
import { test } from 'node:test';
import { allowsReaderDeclaration, readerMedia } from './readerStyles';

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
