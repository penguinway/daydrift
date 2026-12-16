const http = require('node:http');
const { mkdirSync } = require('node:fs');
const { homedir } = require('node:os');
const path = require('node:path');
const express = require('express');
const { WebSocket, WebSocketServer } = require('ws');
const { openStore } = require('./db');
const { bearer, exactly, maxPayload, parseMessage, validPresence } = require('./protocol');

function createServer({ filename, now = Date.now, heartbeatMs = 30000 } = {}) {
  const store = openStore(filename, now);
  const app = express();
  app.disable('x-powered-by');
  app.disable('etag');
  app.enable('strict routing');
  app.enable('case sensitive routing');
  const server = http.createServer(app);
  const wss = new WebSocketServer({ noServer: true, maxPayload });
  const clients = new Map();
  const attempts = new Map();

  // 限制短码猜测和注册，不能用换设备令牌或伪造转发头绕过同一来源的限制。
  function limited(req, action, max) {
    const key = action + ':' + req.socket.remoteAddress;
    let bucket = attempts.get(key);
    if (!bucket || bucket.until <= now()) {
      bucket = { count: 0, until: now() + 60000 };
      attempts.set(key, bucket);
    }
    return ++bucket.count > max;
  }

  function send(ws, message) {
    if (ws.readyState !== WebSocket.OPEN) return;
    if (ws.bufferedAmount > 8 * maxPayload) return ws.terminate();
    ws.send(JSON.stringify(message));
  }

  function notify(id, message) {
    for (const ws of clients.get(id) ?? []) send(ws, message);
  }

  function publish(device, data) {
    const snapshot = store.save(device, data);
    if (!snapshot) return false;
    notify(device.partnerId, { type: 'presence_update', data: snapshot });
    return true;
  }

  function detach(id) {
    const sockets = clients.get(id);
    clients.delete(id);
    for (const ws of sockets ?? []) ws.close(4003, 'unpaired');
  }

  function fail(res, status, error) {
    return res.status(status).json({ error });
  }

  function registration(req) {
    return req.method === 'POST' && req.url === '/api/devices';
  }

  app.use((req, res, next) => {
    res.set('Cache-Control', 'no-store');
    if (!registration(req) && !bearer(req)) return fail(res, 401, 'unauthorized');
    if (!/^\/[a-z]+(?:\/[a-z]+)*$/.test(req.url)) return fail(res, 400, 'invalid_path');
    if ((req.headers['transfer-encoding'] || Number(req.headers['content-length']) > 0) &&
        !req.is('application/json')) return fail(res, 400, 'expected_json');
    next();
  });
  app.use(express.json({ limit: maxPayload, inflate: false }));
  app.use((req, res, next) => {
    // 读完请求体再取当前配对关系，避免慢请求沿用已解绑的授权。
    if (!registration(req)) {
      req.device = store.authenticate(bearer(req));
      if (!req.device) return fail(res, 401, 'unauthorized');
    }
    if (req.url.startsWith('/api/admin/')) return fail(res, 403, 'forbidden');
    const acceptsData = req.method === 'POST' && ['/api/pair/join', '/api/presence'].includes(req.url);
    if (!acceptsData && req.body !== undefined && !exactly(req.body)) {
      return fail(res, 400, 'unexpected_body');
    }
    next();
  });

  app.post('/api/devices', (req, res) => {
    if (limited(req, 'register', 20)) return fail(res, 429, 'rate_limited');
    res.status(201).json(store.register());
  });
  app.get('/api/pair', (req, res) => res.json({ partnerId: req.device.partnerId }));
  app.post('/api/pair/code', (req, res) => {
    if (req.device.partnerId) return fail(res, 403, 'forbidden');
    if (limited(req, 'invite', 10)) return fail(res, 429, 'rate_limited');
    const invite = store.invite(req.device.id);
    if (!invite) return fail(res, 403, 'forbidden');
    res.json(invite);
  });
  app.post('/api/pair/join', (req, res) => {
    if (req.device.partnerId) return fail(res, 403, 'forbidden');
    if (req.body && Object.keys(req.body).some(key => key !== 'code')) return fail(res, 403, 'forbidden');
    if (!exactly(req.body, 'code') || typeof req.body.code !== 'string' ||
        !/^\d{6}$/.test(req.body.code)) return fail(res, 400, 'invalid_code');
    if (limited(req, 'join', 10)) return fail(res, 429, 'rate_limited');
    const pair = store.join(req.device.id, req.body.code);
    if (!pair) return fail(res, 403, 'forbidden');
    res.json(pair);
  });

  function disconnect(req, res) {
    const revoke = req.url === '/api/device';
    const partnerId = store.disconnect(req.device.id, revoke);
    if (!partnerId && !revoke) return fail(res, 403, 'forbidden');
    detach(req.device.id);
    if (partnerId) detach(partnerId);
    res.json({ ok: true });
  }
  app.delete('/api/device', disconnect);
  app.delete('/api/pair', disconnect);

  app.get('/api/presence', (req, res) => {
    if (!req.device.partnerId) return fail(res, 403, 'forbidden');
    res.json({ data: store.snapshot(req.device.partnerId) });
  });
  app.post('/api/presence', (req, res) => {
    if (!req.device.partnerId) return fail(res, 403, 'forbidden');
    if (!validPresence(req.body)) return fail(res, 400, 'invalid_presence');
    if (!publish(req.device, req.body)) return fail(res, 403, 'forbidden');
    res.json({ ok: true });
  });
  app.use((req, res) => fail(res, 404, 'not_found'));
  app.use((error, req, res, next) => {
    if (error.status >= 400 && error.status < 500) return fail(res, error.status, 'invalid_request');
    console.error('HTTP request failed', error.code ?? error.name);
    fail(res, 500, 'internal_error');
  });

  function viewing(id) {
    return Array.from(clients.get(id) ?? []).some(ws => ws.active);
  }

  function setActive(ws, device, active) {
    if (ws.active === active) return;
    const before = viewing(device.id);
    ws.active = active;
    const after = viewing(device.id);
    if (before !== after) notify(device.partnerId, { type: 'viewer_active', data: { active: after } });
  }

  function connected(ws, device) {
    const { id, partnerId } = device;
    if (!clients.has(id)) clients.set(id, new Set());
    const sockets = clients.get(id);
    sockets.add(ws);
    ws.alive = true;
    ws.active = false;
    ws.on('pong', () => { ws.alive = true; });
    ws.on('error', () => ws.terminate());
    ws.on('close', () => {
      // 解绑会先摘掉整组连接，迟到的 close 不能影响后续新配对。
      if (clients.get(id) !== sockets) return;
      setActive(ws, device, false);
      sockets.delete(ws);
      if (!sockets.size) clients.delete(id);
    });
    ws.on('message', (buffer, binary) => {
      if (clients.get(id) !== sockets || ws.readyState !== WebSocket.OPEN) return;
      try {
        const message = !binary && parseMessage(buffer);
        if (!message) return send(ws, { type: 'error', error: 'invalid_message' });
        if (message.type === 'presence_update') {
          if (!publish(device, message.data)) ws.close(4003, 'unpaired');
        } else if (message.type === 'viewer_active') {
          setActive(ws, device, message.data.active);
        } else {
          notify(partnerId, message);
        }
      } catch (error) {
        console.error('WS message failed', error.code ?? error.name);
        ws.close(1011, 'internal_error');
      }
    });
    const data = store.snapshot(partnerId);
    if (data) send(ws, { type: 'presence_update', data });
    if (viewing(partnerId)) send(ws, { type: 'viewer_active', data: { active: true } });
  }

  server.on('upgrade', (req, socket, head) => {
    const reject = status => socket.end(`HTTP/1.1 ${status} ${http.STATUS_CODES[status]}\r\nConnection: close\r\n\r\n`);
    socket.on('error', () => socket.destroy());
    // 严格匹配原始路径，无需用客户端 Host 解析 URL。
    if (req.url !== '/ws') return reject(400);
    try {
      const token = bearer(req);
      const device = token && store.authenticate(token);
      if (!device) return reject(401);
      if (!device.partnerId) return reject(403);
      wss.handleUpgrade(req, socket, head, ws => connected(ws, device));
    } catch (error) {
      console.error('WS upgrade failed', error.code ?? error.name);
      socket.destroy();
    }
  });

  const timer = setInterval(() => {
    for (const [key, bucket] of attempts) {
      if (bucket.until <= now()) attempts.delete(key);
    }
    for (const ws of wss.clients) {
      if (ws.readyState !== WebSocket.OPEN) continue;
      if (!ws.alive) ws.terminate();
      else {
        ws.alive = false;
        ws.ping();
      }
    }
  }, heartbeatMs);
  timer.unref();
  server.once('close', () => {
    clearInterval(timer);
    wss.close();
    store.close();
  });
  server.shutdown = () => {
    for (const ws of wss.clients) ws.terminate();
    server.close();
  };
  return server;
}

if (require.main === module) {
  process.umask(0o077);
  const filename = process.env.DAYDRIFT_DB || path.join(homedir(), '.daydrift', 'daydrift.sqlite');
  mkdirSync(path.dirname(filename), { recursive: true });
  const server = createServer({ filename });
  const port = Number(process.env.PORT || 3000);
  server.listen(port, process.env.HOST || '127.0.0.1', () => {
    console.log(`DayDrift listening on port ${server.address().port}`);
  });
  process.once('SIGTERM', server.shutdown);
  process.once('SIGINT', server.shutdown);
}

module.exports = { createServer };
