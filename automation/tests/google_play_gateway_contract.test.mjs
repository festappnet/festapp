import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const requestTool = path.join(root, 'automation/release/google_play_request.mjs');
const planTool = path.join(root, 'automation/release/google_play_plan.mjs');

test('request helper creates a deterministic exact listing confirmation', () => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'play-request-'));
  const input = path.join(directory, 'input.json');
  const outputA = path.join(directory, 'request-a.json');
  const outputB = path.join(directory, 'request-b.json');
  fs.writeFileSync(input, JSON.stringify({
    packageName: 'example.app',
    operation: 'listing.update',
    language: 'cs-CZ',
    listing: { title: 'Example', shortDescription: 'Description' },
  }));

  const first = JSON.parse(execFileSync(process.execPath, [requestTool, input, outputA], { encoding: 'utf8' }));
  const second = JSON.parse(execFileSync(process.execPath, [requestTool, input, outputB], { encoding: 'utf8' }));
  const request = JSON.parse(fs.readFileSync(outputA, 'utf8'));

  assert.deepEqual(first, second);
  assert.deepEqual(fs.readFileSync(outputA), fs.readFileSync(outputB));
  assert.match(request.confirmation, /^listing\.update\|example\.app\|cs-CZ\|[a-f0-9]{64}$/);
  assert.equal(fs.statSync(outputA).mode & 0o777, 0o600);
});

test('batch planner accepts supported operations and rejects more than thirty', () => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'play-plan-'));
  const valid = path.join(directory, 'valid.json');
  fs.writeFileSync(valid, JSON.stringify([
    { tenant: 'example', packageName: 'example.app', operation: 'app.inspect', requestSha256: 'a'.repeat(64) },
  ]));
  const matrix = JSON.parse(execFileSync(process.execPath, [planTool, valid], { encoding: 'utf8' }));
  assert.equal(matrix.include.length, 1);

  const invalid = path.join(directory, 'invalid.json');
  fs.writeFileSync(invalid, JSON.stringify(Array.from({ length: 31 }, (_, index) => ({
    tenant: `example-${index}`,
    packageName: `example.app${index}`,
    operation: 'app.inspect',
    requestSha256: 'b'.repeat(64),
  }))));
  const result = spawnSync(process.execPath, [planTool, invalid], { encoding: 'utf8' });
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /1 to 30/);
});

test('AV APK selector binds the environment, package, exact version, certificate and private passphrase', t => {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'play-apks-'));
  t.after(() => fs.rmSync(directory, { recursive: true, force: true }));
  const input = path.join(directory, 'input.json');
  const output = path.join(directory, 'protected.json');
  const request = {
    operation: 'app.download-apks', packageName: 'fstapp.AV25', versionCode: 1335,
    apkSigningCertificateSha256: 'a'.repeat(64), apkArtifactPassphrase: 'b'.repeat(64),
  };
  function run(tool, data) {
    fs.writeFileSync(input, JSON.stringify(data));
    return spawnSync(process.execPath, [tool, input, output], { encoding: 'utf8' });
  }
  const prepared = run(requestTool, request);
  assert.equal(prepared.status, 0, prepared.stderr);
  assert.ok(!prepared.stdout.includes(request.apkArtifactPassphrase));
  assert.deepEqual(JSON.parse(fs.readFileSync(output)), request);
  const selector = { tenant: 'absolventskyvelehrad', ...JSON.parse(prepared.stdout) };
  assert.equal(run(planTool, [selector]).status, 0);
  for (const change of [{ packageName: 'example.app' }, { tenant: 'example' }]) {
    assert.notEqual(run(planTool, [{ ...selector, ...change }]).status, 0);
  }
  for (const change of [{ packageName: 'example.app' }, { versionCode: 0 }, { versionCode: '1335' },
    { apkSigningCertificateSha256: 'abc' }, { apkArtifactPassphrase: undefined }, { extra: 'unexpected' }]) {
    assert.notEqual(run(requestTool, { ...request, ...change }).status, 0);
  }
});

test('read-only Play download checks the approved signer and a coherent QA split set before packaging', () => {
  execFileSync('ruby', ['-r', path.join(root, 'automation/release/google_play_apks.rb'), '-e', `
    require 'tmpdir'
    require 'json'
    def reject
      yield
    rescue RuntimeError
      return
    else
      raise 'Unexpected acceptance'
    end
    request = {
      'operation' => 'app.download-apks', 'packageName' => 'fstapp.AV25', 'versionCode' => 1335,
      'apkSigningCertificateSha256' => 'a'*64, 'apkArtifactPassphrase' => 'b'*64
    }
    validate = -> (r) { PlayApks.validate!(r, 'absolventskyvelehrad', 'refs/heads/main') }
    validate.call(request)
    reject { validate.call(request.merge('apkArtifactPassphrase' => 'invalid')) }
    reject { PlayApks.validate!(request, 'different', 'refs/heads/main') }
    reject { PlayApks.validate!(request, 'absolventskyvelehrad', 'refs/heads/other') }
    Apk = Struct.new(:module_name, :variant_id, :split_id, :download_id)
    Group = Struct.new(:certificate_sha256_hash, :generated_universal_apk, :generated_split_apks, :targeting_info)
    Target = Struct.new(:multi_abi_targeting, :texture_compression_format_targeting, :screen_density_targeting, :abi_targeting, :sdk_version_targeting)
    Sdk = Struct.new(:value, :alternatives)
    Variant = Struct.new(:variant_number, :targeting)
    variants = [24, 35, 36].map.with_index do |sdk, i|
      Variant.new(i, Target.new(nil, nil, nil, nil, Sdk.new([Struct.new(:min).new(sdk)], [])))
    end
    info = Struct.new(:package_name, :variant).new('fstapp.AV25', variants)
    splits = ['', 'config.arm64_v8a', 'config.x86', 'config.hdpi', 'config.xhdpi', 'config.cs', 'config.en', 'config.de']
    apks = [0, 1, 2].flat_map { |v| splits.map { |s| Apk.new('base', v, s, 'opaque-' + v.to_s + s) } }
    group = Group.new('a'*64, nil, apks, info)
    expected = ['', 'config.arm64_v8a', 'config.xhdpi', 'config.en', 'config.cs']
    variant, selected = PlayApks.selection(group)
    raise unless variant == 1 && selected.keys == expected && selected.values.all? { |a| a.variant_id == 1 }
    apks.delete(selected.fetch('config.arm64_v8a'))
    reject { PlayApks.selection(group) }
    group.generated_universal_apk = Apk.new(nil, nil, nil, 'opaque-universal')
    raise unless PlayApks.selection(group) == [nil, {'' => group.generated_universal_apk}]

    service = Object.new
    groups = [Group.new('c'*64), group]
    service.define_singleton_method(:list_generatedapks) do |pkg, code|
      raise unless pkg == 'fstapp.AV25' && code == 1335
      Struct.new(:generated_apks).new(groups)
    end
    service.define_singleton_method(:download_generatedapk) do |pkg, code, id, download_dest:|
      raise unless pkg == 'fstapp.AV25' && code == 1335 && id == 'opaque-universal'
      File.binwrite(download_dest, 'fixture')
    end
    PlayApks.define_singleton_method(:tool) do |cmd, *args|
      if cmd.end_with?('/apksigner')
        'Signer #1 certificate SHA-256 digest: ' + 'a'*64
      else
        "package: name='fstapp.AV25' versionCode='1335' versionName='0.20.731'"
      end
    end
    Dir.mktmpdir do |dir|
      ENV['ANDROID_HOME'] = dir
      Dir.mkdir(dir + '/build-tools')
      Dir.mkdir(dir + '/build-tools/36.0.0')
      reject { PlayApks.download(service, request.merge('apkSigningCertificateSha256' => 'e'*64), dir) }
      groups << group
      reject { PlayApks.download(service, request, dir) }
      groups.pop
      receipt = PlayApks.download(service, request, dir)
      raise unless receipt[:apks].first[:sha256] == Digest::SHA256.hexdigest('fixture')
      raise if JSON.generate(receipt).include?('opaque') || JSON.generate(receipt).include?('b'*64)
      reject { PlayApks.verify!(dir, 'mock', '', 1336, 'a'*64) }
      reject { PlayApks.verify!(dir, 'mock', '', 1335, 'f'*64) }
      reject { PlayApks.verify!(dir, 'mock', 'config.en', 1335, 'a'*64) }
      PlayApks.define_singleton_method(:tool) do |cmd, *args|
        if cmd.end_with?('/apksigner')
          [
            'Signer (minSdkVersion=33, maxSdkVersion=2147483647) certificate SHA-256 digest: ' + 'a'*64,
            'Signer (minSdkVersion=24, maxSdkVersion=32) certificate SHA-256 digest: ' + 'e'*64,
            'Source Stamp Signer certificate SHA-256 digest: ' + 'f'*64,
          ].join($/)
        else
          "package: name='fstapp.AV25' versionCode='1335' versionName='0.20.731'"
        end
      end
      PlayApks.verify!(dir, 'mock', '', 1335, 'a'*64)
      reject { PlayApks.verify!(dir, 'mock', '', 1335, 'e'*64) }
      reject { PlayApks.verify!(dir, 'mock', '', 1335, 'f'*64) }
    end
  `], { encoding: 'utf8' });
  const workflow = fs.readFileSync(path.join(root, '.github/workflows/google-play-gateway.yml'), 'utf8');
  assert.match(workflow, /tar -cf play-apks\.tar play-report\.json play-apks\/\*\.apk/);
  assert.match(workflow, /jq -er '\.apkArtifactPassphrase' play-request\.json \| gpg/);
  assert.match(workflow, /'play-apks\.tar\.gpg' \|\| 'play-report\.json\.gpg'/);
});
