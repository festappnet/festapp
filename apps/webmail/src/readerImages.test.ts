import assert from 'node:assert/strict';
import { test } from 'node:test';
import { contentId, readerImage } from './readerImages';

const png = 'data:image/png;base64,iVBORw0KGgo=';
const images = new Map([[contentId('<logo@example.test>'), png]]);

test('embedded raster images and encoded CID references resolve locally', () => {
  for (const source of [png, 'CID:<logo@example.test>', 'cid:logo%40example.test']) {
    assert.deepEqual(readerImage(source, images), { local: png });
  }
});

test('only explicit HTTPS images can be offered for loading', () => {
  const logo = 'https://images.example.test/logo.png';
  assert.deepEqual(readerImage(logo, images), { remote: logo });
  for (const source of ['http://example.test/a', '//example.test/a', 'cid:missing', '/private',
    'https://account@example.test/a', 'https://example.test:9090/a', 'data:image/svg+xml;base64,YQ==']) {
    assert.equal(readerImage(source, images), null);
  }
});
