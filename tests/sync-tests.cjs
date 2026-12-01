const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { spawnSync } = require('node:child_process');

const source = fs.readFileSync(path.join(__dirname, '..', 'journal-sync.js'), 'utf8');
const localKey = 'personal-weight-journal-sync-v1';
const legacyKey = 'personal-weight-journal-v1';
const empty = () => ({ version: 1, entries: [], deleted: [] });
const weight = { id: 'web-weight', kind: 'weight', time: '2026-12-02T07:30', kg: 72.5 };
const dose = { id: 'native-dose', kind: 'dose', time: '2026-12-02T12:30' };
const repository = 'https://api.github.com/repos/dreamingsheng/personal-weight-journal-data';

function client(initial = new Map(), transport = async () => { throw Error('Unexpected network request'); }) {
  const context = vm.createContext({
    module: { exports: {} },
    localStorage: {
      getItem: key => initial.get(key) ?? null,
      setItem: (key, value) => initial.set(key, String(value)),
      removeItem: key => initial.delete(key)
    },
    fetch: transport, TextEncoder, TextDecoder, Uint8Array, atob, btoa,
    AbortController, AbortSignal, setTimeout, clearTimeout, console
  });
  vm.runInContext(source, context, { filename: 'journal-sync.js' });
  return { api: context.module.exports, values: initial };
}

function plain(value) { return JSON.parse(JSON.stringify(value)); }

function native(command, input) {
  const executable = process.argv[2];
  assert(executable, 'Pass the compiled native test bridge for cross-client verification');
  const result = spawnSync(executable, [command], { input: JSON.stringify(input), encoding: 'utf8' });
  assert.equal(result.status, 0, result.stderr || result.stdout);
  return JSON.parse(result.stdout);
}

async function main() {
  const { api } = client();
  const web = api.merge(empty(), { version: 1, entries: [weight], deleted: [] });
  assert.deepEqual(plain(api.merge(web, web)), plain(web));
  const conflict = { ...weight, kg: 73 };
  assert.equal(api.merge(web, { version: 1, entries: [conflict], deleted: [] }).entries[0].kg, 72.5);
  const removed = api.merge(web, { version: 1, entries: [], deleted: ['WEB-WEIGHT'] });
  assert.equal(removed.entries.length, 0);
  assert.deepEqual(plain(removed.deleted), ['web-weight']);
  assert.equal(api.merge(removed, web).entries.length, 0);
  assert.throws(() => api.normalize({ version: 9, entries: [], deleted: [] }));
  assert.throws(() => api.normalize({ version: 1, entries: [{ ...weight, kg: -1 }], deleted: [] }));
  assert.throws(() => api.normalize({ version: 1, entries: [{ ...weight, time: '2026-02-30T08:00' }], deleted: [] }));

  const legacy = new Map([[legacyKey, JSON.stringify([{ ...weight, id: 'OLD-BROWSER-ID' }])]]);
  const migrated = client(legacy).api.readLocal();
  assert.equal(migrated.entries[0].id, 'old-browser-id');
  assert.equal(migrated.entries[0].kg, 72.5);
  assert(legacy.has(legacyKey), 'Keep the original local data available during migration');
  assert.deepEqual(plain(client(legacy).api.readLocal()), plain(migrated));
  const legacyClient = client(legacy);
  await legacyClient.api.remove('OLD-BROWSER-ID');
  assert.equal(client(legacy).api.readLocal().entries.length, 0, 'A deleted migrated record must stay deleted after reopen');
  assert.deepEqual(plain(client(legacy).api.readLocal().deleted), ['old-browser-id']);
  console.log('PASS web migration, validation, idempotence and deletion convergence');

  if (process.argv[2]) {
    const receivedByNative = native('merge', { remote: web, local: empty() });
    assert.equal(receivedByNative.entries.find(record => record.id === weight.id).kg, 72.5);
    const nativeAdded = native('merge', { remote: receivedByNative, local: { version: 1, entries: [dose], deleted: [] } });
    const returnedToWeb = api.merge(nativeAdded, web);
    assert.equal(returnedToWeb.entries.length, 2);
    assert.equal(returnedToWeb.entries.find(record => record.id === dose.id).time, dose.time);
    assert.deepEqual(plain(api.merge(returnedToWeb, returnedToWeb)), plain(returnedToWeb));
    const nativeDeleted = native('merge', { remote: returnedToWeb, local: { version: 1, entries: [], deleted: [weight.id] } });
    assert.equal(api.merge(nativeDeleted, web).entries.length, 1);
    const legacyNative = native('legacy', [{ id: 'f304cc4a-2a8c-4de1-8fd9-9169b3c78bde', time: 817200000, weight: 71.2 }]);
    assert.equal(legacyNative.entries.length, 1);
    assert.equal(legacyNative.entries[0].kg, 71.2);
    api.normalize(legacyNative);
    for (const invalid of [
      { ...weight, kg: 1000 },
      { ...weight, time: '2026-02-30T08:00' },
      { ...weight, id: 'invalid id' }
    ]) {
      const input = { remote: { version: 1, entries: [invalid], deleted: [] }, local: empty() };
      const rejected = spawnSync(process.argv[2], ['merge'], { input: JSON.stringify(input), encoding: 'utf8' });
      assert.notEqual(rejected.status, 0, 'Native decoding must reject malformed shared records');
    }
    console.log('PASS real Swift/JavaScript round trip, native legacy migration and cross-client deletion');
  } else {
    console.log('SKIP native round trip until a macOS-compiled native bridge is supplied');
  }

  let remote = empty();
  let revision = 1;
  let gets = 0;
  let puts = 0;
  let injectConflict = true;
  const values = new Map([[localKey, JSON.stringify(web)], ['personal-weight-journal-github-token', 'test-token']]);
  const local = client(values, async (url, options = {}) => {
    assert.equal(options.redirect, 'error', 'Authenticated requests must reject redirects');
    assert.equal(options.headers.Authorization, 'Bearer test-token');
    if (String(url) === repository) return Response.json({ private: true, full_name: 'dreamingsheng/personal-weight-journal-data' });
    assert(String(url).startsWith(repository + '/contents/journal/entries.json'));
    if ((options.method ?? 'GET') === 'GET') {
      gets++;
      return Response.json({ sha: revision.toString(16).padStart(40, '0'), encoding: 'base64', content: Buffer.from(JSON.stringify(remote)).toString('base64') });
    }
    assert.equal(options.method, 'PUT');
    puts++;
    const payload = JSON.parse(options.body);
    assert.equal(payload.sha, revision.toString(16).padStart(40, '0'));
    if (injectConflict) {
      injectConflict = false;
      remote = { version: 1, entries: [dose], deleted: [] };
      revision++;
      const changedWhileAwaiting = JSON.parse(values.get(localKey));
      changedWhileAwaiting.entries.push({ id: 'inflight-weight', kind: 'weight', time: '2026-12-02T08:00', kg: 72.4 });
      values.set(localKey, JSON.stringify(changedWhileAwaiting));
      return Response.json({ message: 'Conflict' }, { status: 409 });
    }
    remote = JSON.parse(Buffer.from(payload.content, 'base64').toString('utf8'));
    revision++;
    return Response.json({ content: { sha: revision.toString(16).padStart(40, '0') } });
  });
  await local.api.syncOnce('test-token');
  assert(gets >= 2 && puts >= 2, 'A rejected SHA must cause a fresh read and retry');
  assert.equal(remote.entries.length, 3, 'Keep additions from both devices and in-flight local edits');
  assert.deepEqual(plain(local.api.readLocal()), plain(local.api.normalize(remote)));
  const beforeRepeat = puts;
  await local.api.syncOnce('test-token');
  assert.equal(puts, beforeRepeat, 'An unchanged reopen must avoid another commit');
  assert.equal(client(values).api.readLocal().entries.length, 3);
  console.log('PASS mocked GitHub conflict retry, in-flight edits and persisted reopen');

  const privateClient = client(new Map([[localKey, JSON.stringify(web)], ['personal-weight-journal-github-token', 'test-token']]), async () => Response.json({ private: false, full_name: 'dreamingsheng/personal-weight-journal-data' }));
  await assert.rejects(() => privateClient.api.syncOnce('test-token'));
  assert.equal(privateClient.api.readLocal().entries.length, 1);
  console.log('PASS public repository refusal preserves local records');

  let corruptPuts = 0;
  const corruptClient = client(new Map([[localKey, JSON.stringify(web)], ['personal-weight-journal-github-token', 'test-token']]), async (url, options) => {
    if (String(url) === repository) return Response.json({ private: true, full_name: 'dreamingsheng/personal-weight-journal-data' });
    if (options.method === 'PUT') corruptPuts++;
    return Response.json({ sha: 'a'.repeat(40), encoding: 'base64', content: Buffer.from('{broken').toString('base64') });
  });
  await assert.rejects(() => corruptClient.api.syncOnce('test-token'));
  assert.equal(corruptPuts, 0, 'Malformed cloud data must never be replaced with local data');
  assert.deepEqual(plain(corruptClient.api.readLocal()), plain(web));
  console.log('PASS malformed cloud data stops upload and preserves local records');
}

main().catch(error => { console.error(error); process.exitCode = 1; });
