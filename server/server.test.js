const test = require('node:test');
const assert = require('node:assert/strict');
const { once } = require('node:events');
const { mkdtempSync, rmSync, readFileSync } = require('node:fs');
const { tmpdir } = require('node:os');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const { WebSocket } = require('ws');
const { createServer } = require('./server');

async function setup(t, options = {}) {
  const dir = mkdtempSync(path.join(tmpdir(), 'daydrift-'));
  const filename = path.join(dir, 'test.sqlite');
  let server;
  let base;
  async function stop() {
    if (!server?.listening) return;
    const closed = once(server, 'close');
    server.shutdown();
    await closed;
  }
  t.after(async () => {
    await stop();
    rmSync(dir, { recursive: true, force: true });
  });

  async function restart() {
    await stop();
    server = createServer({ filename, ...options });
    server.listen(0, '127.0.0.1');
    await once(server, 'listening');
    base = '127.0.0.1:' + server.address().port;
  }
  await restart();

  const auth = token => token ? { Authorization: 'Bearer ' + token } : {};
  async function api(method, route, token, body, status = 200) {
    const response = await fetch('http://' + base + '/api/' + route, {
      method,
      headers: { ...auth(token), 'Content-Type': 'application/json' },
      body: typeof body === 'string' ? body : JSON.stringify(body),
    });
    const result = await response.json();
    assert.ok([].concat(status).includes(response.status), method + ' ' + route + ' ' + response.status);
    return result;
  }
  const register = () => api('POST', 'devices', null, {}, 201);
  const invite = token => api('POST', 'pair/code', token);
  const join = (token, code, status) => api('POST', 'pair/join', token, { code }, status);
  async function pair(a, b) {
    const { code } = await invite(a.token);
    assert.deepEqual(await join(b.token, code), { partnerId: a.deviceId });
    assert.deepEqual(await api('GET', 'pair', a.token), { partnerId: b.deviceId });
  }
  async function connect(token, route = '/ws', expected = 101, options = {}) {
    const ws = new WebSocket('ws://' + base + route, { headers: auth(token), ...options });
    const queue = [];
    const waiting = [];
    ws.on('message', buffer => {
      const message = JSON.parse(buffer.toString());
      if (waiting.length) waiting.shift()(message);
      else queue.push(message);
    });
    ws.next = () => queue.length ? Promise.resolve(queue.shift()) :
      new Promise(resolve => waiting.push(resolve));
    ws.write = (type, data) => ws.send(JSON.stringify({ type, data }));
    if (expected !== 101) {
      const [, response] = await once(ws, 'unexpected-response');
      response.resume();
      assert.equal(response.statusCode, expected);
      return;
    }
    await once(ws, 'open');
    return ws;
  }
  return { api, register, invite, join, pair, connect, restart, filename };
}

const run = (name, fn) => test(name, { timeout: 6000 }, fn);

run('匿名、伪造令牌和未配对设备无法访问状态或配对他人', async t => {
  const { register, api, connect } = await setup(t);
  const a = await register();
  for (const token of [undefined, 'x'.repeat(43), '__proto__', 'constructor']) {
    await api('GET', 'presence', token, undefined, 401);
    await api('POST', 'presence', token, { battery: 80 }, 401);
    await api('POST', 'pair/join', token, { code: '123456' }, 401);
    await connect(token, '/ws', 401);
  }
  await api('POST', 'admin/pair', null, { user1: 'a', user2: 'b' }, 401);
  await api('POST', 'admin/pair', a.token, { user1: 'a', user2: 'b' }, 403);
  await api('POST', 'pair/join', a.token, { code: '123456', deviceId: 'b' }, 403);
  await api('GET', 'status/__proto__', null, undefined, 401);
  await api('GET', 'presence', a.token, undefined, 403);
  await api('POST', 'presence', a.token, { battery: 42 }, 403);
  await api('DELETE', 'pair', a.token, undefined, 403);
  await connect(a.token, '/ws', 403);
});

run('同一邀请码并发兑换只有一位成功，另一位无权访问', async t => {
  const { register, api, invite, connect } = await setup(t);
  const [a, b, c] = await Promise.all([register(), register(), register()]);
  const { code } = await invite(a.token);
  const attempts = await Promise.all([b, c].map(async device => {
    const result = await api('POST', 'pair/join', device.token, { code }, [200, 403]);
    return { device, result };
  }));
  const accepted = attempts.filter(({ result }) => result.partnerId === a.deviceId);
  assert.equal(accepted.length, 1);
  const partner = accepted[0].device;
  const other = partner === b ? c : b;
  assert.deepEqual(await api('GET', 'pair', a.token), { partnerId: partner.deviceId });
  assert.deepEqual(await api('GET', 'pair', other.token), { partnerId: null });
  await api('GET', 'presence', other.token, undefined, 403);
  await connect(other.token, '/ws', 403);
});

run('邀请码过期、替换、自配、复用、越权和双方未消费码', async t => {
  let time = Date.now();
  const { register, api, invite, join, restart } = await setup(t, { now: () => time });
  const [a, b, c] = await Promise.all([register(), register(), register()]);
  const first = await invite(a.token);
  assert.match(first.code, /^\d{6}$/);
  assert.equal(Date.parse(first.expiresAt), time + 300000);
  await join(a.token, first.code, 403);
  time += 300000;
  await join(b.token, first.code, 403);
  const second = await invite(a.token);
  const third = await invite(a.token);
  await join(b.token, second.code, 403);
  await join(b.token, 123456, 400);
  const other = await invite(b.token);
  await restart();
  await join(b.token, third.code);
  await join(c.token, third.code, 403);
  await join(c.token, other.code, 403);
  const spare = await invite(c.token);
  await join(a.token, spare.code, 403);
  await api('POST', 'pair/code', b.token, undefined, 403);
  assert.deepEqual(await api('GET', 'pair', b.token), { partnerId: a.deviceId });
  await api('DELETE', 'pair', b.token);
  await join(c.token, third.code, 403);
  await join(c.token, other.code, 403);
});

run('注册新令牌不能绕过配对码猜测频率限制', async t => {
  let time = Date.now();
  const { register, join } = await setup(t, { now: () => time });
  const a = await register();
  for (let n = 0; n < 10; n++) await join(a.token, '999999', 403);
  const b = await register();
  await join(b.token, '999999', 429);
  time += 60000;
  await join(b.token, '999999', 403);
});

run('快照全量覆盖，重启保留配对、最新快照和令牌摘要', async t => {
  const { register, api, pair, connect, restart, filename } = await setup(t);
  const a = await register();
  const b = await register();
  await pair(a, b);
  assert.deepEqual(await api('GET', 'presence', b.token), { data: null });
  await api('POST', 'presence', a.token, { latitude: 31.2, longitude: 121.5, appName: 'old_place_marker' });
  await api('POST', 'presence', a.token, { battery: 67, screenOn: false });
  const { data } = await api('GET', 'presence', b.token);
  assert.deepEqual(data, { battery: 67, screenOn: false, updatedAt: new Date(data.updatedAt).toISOString() });
  assert.deepEqual(await api('GET', 'presence', a.token), { data: null });
  await restart();
  assert.deepEqual(await api('GET', 'pair', b.token), { partnerId: a.deviceId });
  assert.deepEqual(await api('GET', 'presence', b.token), { data });
  const bytes = readFileSync(filename);
  for (const secret of [a.token, b.token, 'old_place_marker']) assert.equal(bytes.includes(secret), false);
  const ws = await connect(b.token);
  assert.deepEqual(await ws.next(), { type: 'presence_update', data });
  await api('POST', 'presence', a.token, { paused: true });
  assert.deepEqual((await ws.next()).data, (await api('GET', 'presence', b.token)).data);
});

run('畸形 URL、原型键、无效定位与越界消息均不影响后续读写', async t => {
  const { register, api, pair, connect } = await setup(t);
  const a = await register();
  const b = await register();
  await pair(a, b);
  for (const route of ['//', '/ws?userId=constructor', '/%zz', '/ws/']) await connect(a.token, route, 400);
  await api('GET', '/pair', a.token, undefined, 400);
  await api('POST', 'presence', a.token, '{', 400);
  await api('POST', 'presence', a.token, { appName: 'x'.repeat(8500) }, 413);
  for (const data of ['{"__proto__":{}}', { constructor: 'x' }, [], {}, { battery: 101 },
    { partnerId: b.deviceId }, { userId: a.deviceId }, { latitude: 12 },
    { latitude: 95, longitude: 2 }, { paused: true, appName: 'x' }, { updatedAt: 'fake' }]) {
    await api('POST', 'presence', a.token, data, 400);
  }
  const ws = await connect(a.token);
  const peer = await connect(b.token);
  for (const raw of [Buffer.from('{}'), '{', 'null', '{"type":"__proto__","data":{}}',
    '{"type":"presence_update","data":{"__proto__":"x"}}',
    '{"type":"nudge","data":{"kind":"poke"},"target":"c"}',
    '{"type":"nudge","data":{"kind":"unknown"}}',
    '{"type":"viewer_active","data":{"active":1}}',
    JSON.stringify({ type: 'mood', data: { text: 'x'.repeat(81) } })]) {
    ws.send(raw);
    assert.deepEqual(await ws.next(), { type: 'error', error: 'invalid_message' });
  }
  assert.deepEqual(await api('GET', 'presence', b.token), { data: null });
  ws.write('presence_update', { battery: 90 });
  assert.equal((await peer.next()).data.battery, 90);
  ws.send('a'.repeat(8193));
  assert.equal((await once(ws, 'close'))[0], 1009);
  assert.equal((await api('GET', 'presence', b.token)).data.battery, 90);
});

run('viewer_active 合并多连接，心情和戳一下仅发给当前伙伴', async t => {
  const { register, pair, connect, api } = await setup(t);
  const a = await register();
  const b = await register();
  await pair(a, b);
  const first = await connect(a.token);
  const second = await connect(a.token);
  const peer = await connect(b.token);
  const active = { type: 'viewer_active', data: { active: true } };
  first.write(active.type, active.data);
  assert.deepEqual(await peer.next(), active);
  second.write(active.type, active.data);
  second.write('mood', { text: '开心' });
  assert.deepEqual(await peer.next(), { type: 'mood', data: { text: '开心' } });
  const peer2 = await connect(b.token);
  assert.deepEqual(await peer2.next(), active);
  first.close();
  await once(first, 'close');
  for (const kind of ['heartbeat', 'poke']) {
    second.write('nudge', { kind });
    assert.deepEqual(await peer.next(), { type: 'nudge', data: { kind } });
  }
  second.close();
  assert.deepEqual(await peer.next(), { type: 'viewer_active', data: { active: false } });
  assert.deepEqual(await api('GET', 'presence', b.token), { data: null });
});

run('解绑立即切断双方推送、清空快照，重配与独立吊销不泄漏旧状态', async t => {
  const { register, pair, connect, api, restart, filename } = await setup(t);
  const a = await register();
  const b = await register();
  const c = await register();
  await pair(a, b);
  const sender = await connect(a.token);
  const oldPeer = await connect(b.token);
  await api('POST', 'presence', a.token, { place: '家' });
  await api('POST', 'presence', b.token, { place: '学校' });
  assert.equal((await oldPeer.next()).data.place, '家');
  assert.equal((await sender.next()).data.place, '学校');
  const closed = [sender, oldPeer].map(ws => once(ws, 'close'));
  await api('DELETE', 'pair', a.token);
  for (const result of await Promise.all(closed)) assert.equal(result[0], 4003);
  const db = new DatabaseSync(filename, { readOnly: true });
  try {
    assert.equal(db.prepare('SELECT count(*) AS n FROM devices WHERE snapshot IS NOT NULL').get().n, 0);
  } finally {
    db.close();
  }
  await connect(b.token, '/ws', 403);
  await api('GET', 'presence', b.token, undefined, 403);
  await pair(a, c);
  assert.deepEqual(await api('GET', 'presence', c.token), { data: null });
  const newPeer = await connect(c.token);
  await api('POST', 'presence', a.token, { place: '公司' });
  assert.equal((await newPeer.next()).data.place, '公司');
  assert.equal(oldPeer.readyState, WebSocket.CLOSED);
  const revoked = once(newPeer, 'close');
  await api('DELETE', 'device', a.token);
  assert.equal((await revoked)[0], 4003);
  await restart();
  await api('GET', 'pair', a.token, undefined, 401);
  await connect(a.token, '/ws', 401);
  assert.deepEqual(await api('GET', 'pair', c.token), { partnerId: null });
  await pair(b, c);
});

run('未回复 Ping 的连接被清理，正常连接仍能接收消息', async t => {
  const { register, pair, connect, api } = await setup(t, { heartbeatMs: 100 });
  const a = await register();
  const b = await register();
  await pair(a, b);
  const live = await connect(a.token);
  const silent = await connect(a.token, '/ws', 101, { autoPong: false });
  assert.equal((await once(silent, 'close'))[0], 1006);
  await api('POST', 'presence', b.token, { battery: 98 });
  assert.equal((await live.next()).data.battery, 98);
});
