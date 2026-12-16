const maxPayload = 8 * 1024;

function isObject(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function exactly(value, ...keys) {
  return isObject(value) && Object.keys(value).length === keys.length &&
    keys.every(key => Object.hasOwn(value, key));
}

function bearer(req) {
  const auth = req.headers.authorization;
  if (typeof auth !== 'string') return null;
  return /^Bearer ([A-Za-z0-9_-]{43})$/i.exec(auth)?.[1] ?? null;
}

const text = max => v => typeof v === 'string' && v.length <= max && !/[\u0000-\u001f]/.test(v);
const bool = v => typeof v === 'boolean';
const range = (min, max) => v => Number.isFinite(v) && v >= min && v <= max;
const fields = {
  latitude: range(-90, 90),
  longitude: range(-180, 180),
  accuracy: range(0, 40075000),
  place: text(80),
  packageName: text(255),
  appName: text(100),
  durationSeconds: v => Number.isSafeInteger(v) && v >= 0,
  screenOn: bool,
  locked: bool,
  battery: v => Number.isInteger(v) && v >= 0 && v <= 100,
  charging: bool,
  silent: bool,
  headphones: bool,
  paused: bool,
};

function validPresence(data) {
  if (!isObject(data) || !Object.keys(data).length) return false;
  if ((data.latitude == null) !== (data.longitude == null)) return false;
  if (data.accuracy != null && data.latitude == null) return false;
  return Object.entries(data).every(([key, value]) =>
    Object.hasOwn(fields, key) && (value === null ||
      ((!data.paused || key === 'paused') && fields[key](value))));
}

function parseMessage(buffer) {
  let message;
  try {
    message = JSON.parse(buffer.toString());
  } catch (error) {
    if (error instanceof SyntaxError) return null;
    throw error;
  }
  if (!exactly(message, 'type', 'data')) return null;
  const { type, data } = message;
  switch (type) {
    case 'presence_update':
      return validPresence(data) ? message : null;
    case 'viewer_active':
      return exactly(data, 'active') && bool(data.active) ? message : null;
    case 'mood':
      return exactly(data, 'text') && text(80)(data.text) ? message : null;
    case 'nudge':
      return exactly(data, 'kind') && ['heartbeat', 'poke'].includes(data.kind) ? message : null;
    default:
      return null;
  }
}

module.exports = { maxPayload, exactly, bearer, validPresence, parseMessage };
