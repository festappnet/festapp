import {test} from 'node:test';
import assert from 'node:assert/strict';
import {mkdtemp, mkdir, writeFile, readFile, rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import path from 'node:path';
import {spawnSync} from 'node:child_process';
import {createHash} from 'node:crypto';

test('legacy tenant favicon replaces both Vite entry and public copies', async () => {
  const policy = await readFile(new URL('../tenant-overlays/generated.paths', import.meta.url), 'utf8');
  assert.ok(policy.split('\n').includes('web_client/favicon.ico'), 'Vite favicon is a generated leaf owned by main');
  const root = await mkdtemp(path.join(tmpdir(), 'festapp-brand-'));
  try {
    await mkdir(path.join(root, 'web'));
    await mkdir(path.join(root, 'web_client'));
    const icon = Buffer.from('selected tenant icon');
    await writeFile(path.join(root, 'web/favicon.ico'), icon);
    await writeFile(path.join(root, 'web_client/favicon.ico'), 'previous product icon');
    await writeFile(path.join(root, 'logo.svg'), '<svg xmlns="http://www.w3.org/2000/svg"/>');
    const result = spawnSync('python3', ['automation/configure_brand_assets.py', '--root', root,
      '--logo', 'logo.svg', '--dark-logo', 'logo.svg', '--loading-style', 'spinner'],
      {cwd: path.resolve(import.meta.dirname, '../..'), encoding: 'utf8'});
    assert.equal(result.status, 0, result.stderr);
    for (const target of ['web_client/favicon.ico', 'web_client/public/favicon.ico']) {
      assert.deepEqual(await readFile(path.join(root, target)), icon, target);
    }
  } finally { await rm(root, {recursive: true, force: true}); }
});


test('opt-in PWA icon URLs follow the selected artwork and preserve app identity', async () => {
  const root = await mkdtemp(path.join(tmpdir(), 'festapp-pwa-brand-'));
  const iconSources = [
    {src: '/android-chrome-192x192.png', sizes: '192x192'},
    {src: '/android-chrome-512x512.png?theme=light', sizes: '512x512'},
    {src: 'https://other.invalid/android-chrome-192x192.png', sizes: '192x192'},
  ];
  const original = {name: 'AV', id: '/', start_url: '/', scope: '/', icons: iconSources};
  const manifests = ['web/site.webmanifest', 'web_client/public/site.webmanifest'];
  const manifestContents = async () => Promise.all(manifests.map(async (file) =>
    JSON.parse(await readFile(path.join(root, file), 'utf8'))));
  const generate = (...options) => {
    const result = spawnSync('python3', ['automation/configure_brand_assets.py', '--root', root,
      '--logo', 'logo.svg', '--dark-logo', 'logo.svg', '--loading-style', 'spinner', ...options],
    {cwd: path.resolve(import.meta.dirname, '../..'), encoding: 'utf8'});
    assert.equal(result.status, 0, result.stderr);
  };
  const expectedVersion = (bytes) => createHash('sha256').update(bytes).digest('hex').slice(0, 12);
  try {
    await mkdir(path.join(root, 'web'));
    await mkdir(path.join(root, 'web_client/public'), {recursive: true});
    await writeFile(path.join(root, 'logo.svg'), '<svg xmlns="http://www.w3.org/2000/svg"/>');
    for (const file of manifests) await writeFile(path.join(root, file), JSON.stringify(original));
    await writeFile(path.join(root, 'web/android-chrome-192x192.png'), 'AV mark 192');
    await writeFile(path.join(root, 'web/android-chrome-512x512.png'), 'AV mark 512');

    generate('--version-pwa-icons');
    const initial = await manifestContents();
    for (const manifest of initial) {
      assert.deepEqual(manifest, {...original, icons: [
        {...iconSources[0], src: '/android-chrome-192x192.png?festapp-icon=' + expectedVersion('AV mark 192')},
        {...iconSources[1], src: '/android-chrome-512x512.png?theme=light&festapp-icon=' + expectedVersion('AV mark 512')},
        iconSources[2],
      ]});
    }
    generate('--version-pwa-icons');
    assert.deepEqual(await manifestContents(), initial);

    await writeFile(path.join(root, 'web/android-chrome-192x192.png'), 'Updated AV mark 192');
    generate('--version-pwa-icons');
    for (const [index, manifest] of (await manifestContents()).entries()) {
      assert.equal(manifest.icons[0].src, '/android-chrome-192x192.png?festapp-icon=' + expectedVersion('Updated AV mark 192'));
      assert.deepEqual(manifest.icons.slice(1), initial[index].icons.slice(1));
    }

    generate();
    assert.deepEqual(await manifestContents(), [original, original]);
  } finally { await rm(root, {recursive: true, force: true}); }
});

test('AV branding requires its own icons and uses their content keys in both browser shells', async () => {
  const root = await mkdtemp(path.join(tmpdir(), 'festapp-av-brand-'));
  const directory = 'assets/brand/absolventsky-velehrad/web-icons';
  const product = 'assets/brand/vstupenky-online/web-icons';
  const logo = 'assets/icons/absolventsky-velehrad.png';
  const icons = ['favicon.ico', 'favicon-16x16.png', 'favicon-32x32.png',
    'android-chrome-192x192.png', 'android-chrome-512x512.png', 'apple-touch-icon.png'];
  const run = (...args) => spawnSync('python3', ['automation/configure_brand_assets.py', '--root', root,
    '--logo', logo, '--dark-logo', logo, '--loading-style', 'spinner',
    '--tenant-id', 'absolventskyvelehrad', ...args], {cwd: path.resolve(import.meta.dirname, '../..'), encoding: 'utf8'});
  try {
    for (const dir of ['web', 'web_client', 'assets/icons', directory, product]) {
      await mkdir(path.join(root, dir), {recursive: true});
    }
    const png = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jR1sAAAAASUVORK5CYII=', 'base64');
    await writeFile(path.join(root, logo), png);
    for (const shell of ['web/index.html', 'web_client/index.html']) {
      await writeFile(path.join(root, shell), '<link rel="shortcut icon" href="/favicon.ico">');
    }
    assert.match(run().stderr, /requires its own web icons/);
    assert.match(run('--icon-dir', product).stderr, /requires its own web icons/);
    assert.match(run('--icon-dir', directory, '--logo', 'assets/icons/fstappicon.png').stderr, /requires its own logo/);
    assert.match(run('--icon-dir', directory).stderr, /Missing configured icon/);

    for (const name of icons) await writeFile(path.join(root, directory, name), `AV ${name}`);
    await writeFile(path.join(root, product, 'favicon.ico'), 'AV favicon.ico');
    assert.match(run('--icon-dir', directory).stderr, /vstupenky-online icon/);

    await writeFile(path.join(root, product, 'favicon.ico'), 'ticketing icon');
    const result = run('--icon-dir', directory, '--version-pwa-icons');
    assert.equal(result.status, 0, result.stderr);
    const stamp = createHash('sha256').update('AV favicon.ico').digest('hex').slice(0, 12);
    for (const shell of ['web/index.html', 'web_client/index.html']) {
      assert.match(await readFile(path.join(root, shell), 'utf8'), new RegExp(`festapp-icon=${stamp}`));
    }
    assert.equal(await readFile(path.join(root, 'web_client/public/favicon.ico'), 'utf8'), 'AV favicon.ico');
  } finally { await rm(root, {recursive: true, force: true}); }
});
