'use strict';

const JournalSync = (() => {
  const repo = 'dreamingsheng/personal-weight-journal-data';
  const api = 'https://api.github.com/repos/' + repo;
  const file = '/contents/journal/entries.json';
  const key = 'personal-weight-journal-sync-v1';
  const legacyKey = 'personal-weight-journal-v1';
  const tokenKey = 'personal-weight-journal-github-token';

  function empty() {
    return { version: 1, entries: [], deleted: [] };
  }

  function invalid() {
    throw new Error('记录文件格式异常，已暂停同步。');
  }

  function idOf(value) {
    if (typeof value !== 'string' || !/^[a-z0-9][a-z0-9._:-]{0,127}$/i.test(value)) invalid();
    return value.toLowerCase();
  }

  function normalize(doc) {
    if (doc?.version !== 1 || !Array.isArray(doc.entries) || !Array.isArray(doc.deleted)) invalid();
    const deleted = new Set(doc.deleted.map(idOf));
    const entries = new Map();
    for (const item of doc.entries) {
      if (!item || typeof item.time !== 'string' || !/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}$/.test(item.time)) invalid();
      const date = new Date(item.time + ':00Z');
      if (!Number.isFinite(date.getTime()) || date.toISOString().slice(0,16) !== item.time) invalid();
      const record = { id: idOf(item.id), kind: item.kind, time: item.time };
      if (item.kind === 'weight') {
        if (!Number.isFinite(item.kg) || item.kg < 0.1 || item.kg > 999) invalid();
        record.kg = item.kg;
      } else if (item.kind !== 'dose' || item.kg !== undefined) {
        invalid();
      }
      if (deleted.has(record.id)) continue;
      if (entries.has(record.id) && JSON.stringify(entries.get(record.id)) !== JSON.stringify(record)) invalid();
      entries.set(record.id, record);
    }
    return { version: 1, entries: [...entries.keys()].sort().map(id => entries.get(id)), deleted: [...deleted].sort() };
  }

  function merge(remote, local) {
    const first = normalize(remote);
    const second = normalize(local);
    const existing = new Set(first.entries.map(entry => entry.id));
    return normalize({
      version: 1,
      entries: first.entries.concat(second.entries.filter(entry => !existing.has(entry.id))),
      deleted: first.deleted.concat(second.deleted)
    });
  }

  function readLocal() {
    const stored = localStorage.getItem(key);
    const journal = stored === null ? empty() : normalize(JSON.parse(stored));
    const legacy = localStorage.getItem(legacyKey);
    if (legacy === null) return journal;
    return merge(journal, { version: 1, entries: JSON.parse(legacy), deleted: [] });
  }

  async function modify(change) {
    const operation = () => {
      const journal = normalize(change(readLocal()));
      const encoded = JSON.stringify(journal);
      if (encoded !== localStorage.getItem(key)) localStorage.setItem(key, encoded);
      return journal;
    };
    // 同一浏览器的多个标签页按顺序修改记录和删除标记。
    if (globalThis.navigator?.locks) return navigator.locks.request(key, operation);
    return operation();
  }

  function add(record) {
    return modify(local => merge(local, {version: 1, entries: [record], deleted: []}));
  }

  function remove(id) {
    return modify(local => merge(local, {version: 1, entries: [], deleted: [id]}));
  }

  function encode(doc) {
    const bytes = new TextEncoder().encode(JSON.stringify(doc));
    let binary = '';
    for (const byte of bytes) binary += String.fromCharCode(byte);
    return btoa(binary);
  }

  function decode(fileData) {
    if (!/^[a-f0-9]{40}$/i.test(fileData?.sha) || fileData.encoding !== 'base64' || typeof fileData.content !== 'string') invalid();
    const bytes = Uint8Array.from(atob(fileData.content), char => char.charCodeAt(0));
    return normalize(JSON.parse(new TextDecoder('utf-8', {fatal:true}).decode(bytes)));
  }

  function checkToken(token) {
    if (!token || localStorage.getItem(tokenKey) !== token) throw new Error('本浏览器的同步连接已变更。');
  }

  async function request(token, path, body) {
    checkToken(token);
    const response = await fetch(api + path, {
      method: body ? 'PUT' : 'GET',
      headers: {
        Authorization: 'Bearer ' + token, Accept: 'application/vnd.github+json',
        ...(body ? {'Content-Type': 'application/json'} : {})
      },
      body: body ? JSON.stringify(body) : undefined,
      redirect: 'error', credentials: 'omit', cache: 'no-store', referrerPolicy: 'no-referrer',
      signal: AbortSignal.timeout(25000)
    });
    checkToken(token);
    if (response.ok || (body && [409, 422].includes(response.status))) return response;
    const stage = body ? '上传记录' : path ? '读取记录' : '连接仓库';
    if (response.status === 401) throw new Error(stage + '时 GitHub 返回 401：请清除旧令牌，再连接新生成的令牌。');
    if (response.status === 403) {
      if (response.headers.get('X-RateLimit-Remaining') === '0') throw new Error(stage + '时已达到 GitHub 请求限额（403），请稍后重试。');
      throw new Error(stage + '被 GitHub 拒绝（403）。请检查令牌对日记仓库的 Contents ' + (body ? '写入' : '读取') + '权限。');
    }
    if (response.status === 404) throw new Error(stage + '时 GitHub 返回 404：请在令牌的 Repository access 中勾选 personal-weight-journal-data。');
    throw new Error('GitHub 返回 ' + response.status + '，请稍后重试。');
  }

  async function syncOnce(token) {
    const metadata = await (await request(token, '')).json();
    if (metadata.private !== true || metadata.full_name !== repo) throw new Error('仓库隐私或名称已变更，已暂停同步。');
    for (let i = 0; i < 4; i++) {
      const contents = await (await request(token, file + '?ref=main')).json();
      const remote = decode(contents);
      const combined = await modify(local => {
        checkToken(token);
        return merge(remote, local);
      });
      if (JSON.stringify(remote) === JSON.stringify(combined)) return;
      const result = await request(token, file, { message: 'Sync journal', branch: 'main', sha: contents.sha, content: encode(combined) });
      if (result.ok) return;
    }
    throw new Error('其他设备正在更新记录，请稍后重试。');
  }

  return { key, legacyKey, tokenKey, normalize, merge, readLocal, add, remove, syncOnce };
})();

if (typeof module !== 'undefined' && module.exports) module.exports = JournalSync;
