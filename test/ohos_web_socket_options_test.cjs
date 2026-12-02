const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { test } = require('node:test');

const ts = require(process.env.OHOS_ETS_TYPESCRIPT || 'typescript');
const plugin = join(__dirname, '../ohos/src/main/ets/components/plugin');

function compile(name, source = join(plugin, name + '.ets')) {
  const { outputText } = ts.transpileModule(readFileSync(source, 'utf8'), {
    fileName: name + '.ets',
    compilerOptions: {
      module: ts.ModuleKind.CommonJS,
      target: ts.ScriptTarget.ES2021,
      esModuleInterop: true,
    },
  });
  return new Function('module', 'exports', 'require', 'setTimeout', 'clearTimeout', outputText);
}

const compileManager = compile('URLSessionManager');
const compileApi = compile('NativeHttpApiImpl');
const appSource = process.env.IMMICH_OHOS_COOKIE_SOURCE;
const compileAppManager = appSource && compile('URLSessionManager', appSource);
const url = 'wss://photos.example.test/socket';
const caPath = '/files/ssl_client_cert/ca_bundle.pem';
const p12Path = '/files/ssl_client_cert/client_cert.p12';

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

function settleTurn() {
  return new Promise((resolve) => setImmediate(resolve));
}

class MockUri {
  constructor(value) {
    const parsed = new URL(value);
    this.scheme = parsed.protocol.slice(0, -1);
    this.host = parsed.hostname;
    this.path = parsed.pathname;
    this.userInfo = parsed.username ? parsed.username + ':' + parsed.password : '';
  }
}

class MockSocket {
  handlers = new Map();
  accepted = deferred();
  closes = 0;

  on(event, callback) { this.handlers.set(event, callback); }
  off(event) { this.handlers.delete(event); }
  emit(event, ...args) { this.handlers.get(event)?.(...args); }
  connect(target, options) {
    this.target = target;
    this.options = options;
    return this.accepted.promise;
  }
  async close() {
    this.closes++;
    return this.closeReply && this.closes === 1 ? this.closeReply.promise : (this.closeAccepted ?? true);
  }
}

function harness() {
  const sockets = [];
  const failures = [];
  const closes = [];
  const settings = new Map();
  const files = new Map();
  const directories = new Set();
  const removals = [];
  const handles = new Map();
  const inodes = new Map();
  const locks = new Map();
  const parsedIdentities = [];
  const context = { filesDir: '/files', cacheDir: '/cache', getApplicationContext() { return this; } };
  const pref = {
    getSync: (name, fallback) => settings.get(name) ?? fallback,
    hasSync: (name) => settings.has(name),
    putSync: (name, value) => settings.set(name, value),
    deleteSync: (name) => settings.delete(name),
    flushSync: () => {},
  };
  let sequence = 0;
  let descriptor = 0;
  let inodeSequence = 0n;
  const inodeFor = (path) => {
    if (!inodes.has(path)) inodes.set(path, ++inodeSequence);
    return inodes.get(path);
  };
  function fileError(code) {
    return Object.assign(new Error('Test filesystem error ' + code), { code });
  }
  let encoded = async () => ({ data: Uint8Array.of(1, 2, 3) });
  let parseError;
  const fileSystem = {
    OpenMode: { READ_ONLY: 0, READ_WRITE: 2, CREATE: 64, WRITE_ONLY: 1, NOFOLLOW: 131072 },
    accessSync: (path) => files.has(path),
    listFileSync: (path) => [...directories].filter((dir) => dir.startsWith(path + '/')).map((dir) => dir.slice(path.length + 1)),
    lstatSync(path) {
      if (!files.has(path) && !directories.has(path)) throw fileError(13900002);
      return { size: files.get(path)?.length ?? 0, ino: inodeFor(path), isDirectory: () => directories.has(path) };
    },
    statSync(path) {
      return typeof path === 'number' ? { ino: handles.get(path).inode } : this.lstatSync(path);
    },
    openSync(path, flags) {
      if (!files.has(path) && flags & this.OpenMode.CREATE) files.set(path, Buffer.alloc(0));
      if (!files.has(path)) throw fileError(13900002);
      const fd = ++descriptor;
      const inode = inodeFor(path);
      handles.set(fd, { path, inode });
      return { fd, tryLock(exclusive) {
        assert.equal(exclusive, true);
        if (locks.has(inode)) throw fileError(13900034);
        locks.set(inode, fd);
      } };
    },
    pathFor: (fd) => handles.get(fd).path,
    readSync: (fd, buffer) => files.get(handles.get(fd).path).copy(Buffer.from(buffer)),
    writeSync(fd, text) {
      files.set(this.pathFor(fd), Buffer.from(text));
      return text.length;
    },
    closeSync(file) {
      const { inode } = handles.get(file.fd);
      if (locks.get(inode) === file.fd) locks.delete(inode);
      handles.delete(file.fd);
    },
    renameSync(source, destination) {
      files.set(destination, files.get(source));
      inodes.set(destination, inodes.get(source));
      files.delete(source);
      inodes.delete(source);
    },
    mkdtempSync(prefix) {
      const path = prefix + (++sequence);
      directories.add(path);
      return path;
    },
    rmdirSync(path) {
      if ([...files.keys()].some((name) => name.startsWith(path + '/'))) {
        throw Object.assign(new Error('Directory not empty'), { code: 13900032 });
      }
      assert.ok(directories.delete(path));
      removals.push(path);
    },
    unlinkSync(path) {
      if (!files.delete(path)) {
        throw Object.assign(new Error('File not found'), { code: 13900002 });
      }
      inodes.delete(path);
      removals.push(path);
    },
  };
  class FlutterError extends Error {
    constructor(code, name, message) { super(message); this.name = name; this.code = code; }
  }
  const modules = {
    '@kit.AbilityKit': { sendableContextManager: { convertFromContext: (value) => value } },
    '@kit.ArkTS': { uri: { URI: MockUri } },
    '@kit.ArkData': { preferences: { getPreferencesSync: () => pref } },
    '@kit.DeviceCertificateKit': { cert: {
      EncodingBaseFormat: { PEM: 0 },
      parsePkcs12: (bytes, config) => {
        if (parseError) throw parseError;
        parsedIdentities.push([Buffer.from(bytes).toString(), config.password]);
        return { cert: { getEncoded: () => encoded() }, privateKey: 'synthetic-test-key' };
      },
    } },
    '@kit.NetworkKit': { http: { CertType: { P12: 'P12' } } },
    '@ohos.bundle.bundleManager': {
      BundleFlag: { GET_BUNDLE_INFO_WITH_APPLICATION: 1 },
      getBundleInfoForSelfSync: () => ({ versionName: 'test' }),
    },
    '@ohos.file.fs': fileSystem,
    '@ohos.net.webSocket': { createWebSocket: () => {
      const socket = new MockSocket();
      sockets.push(socket);
      return socket;
    } },
    '@ohos.util': { Base64Helper: class {
      encodeToStringSync(data) { return Buffer.from(data).toString('base64'); }
    } },
    './NativeHttpApiOhos.g': {
      FlutterError,
      NativeHttpApiOhos: class {},
      NativeHttpFlutterApiOhos: class {
        onWebSocketError(...args) { failures.push(args.slice(0, 3)); }
        onWebSocketClosed(...args) { closes.push(args.slice(0, 3)); }
      },
    },
    './NativeHttpRequestWorkerModels': {},
    './NativeMultipartUploadWorkerModels': {},
  };

  function load(compiled) {
    const module = { exports: {} };
    compiled(module, module.exports, (name) => {
      assert.ok(Object.hasOwn(modules, name), 'Unexpected mock import: ' + name);
      return modules[name];
    }, (callback, timeout) => setTimeout(callback, timeout === 5000 ? 25 : timeout), clearTimeout);
    return module.exports;
  }
  modules['./URLSessionManager'] = load(compileManager);
  const api = new (load(compileApi).NativeHttpApiImpl)(context, {});

  function connect(id, timeout = 1000, headers = new Map(), target = url) {
    const request = {
      getUrl: () => target,
      getHeaders: () => headers,
      getProtocols: () => ['immich'],
      getConnectTimeoutMs: () => timeout,
    };
    const outcome = deferred();
    const calls = [];
    api.connectWebSocket(id, request, {
      success(value) { calls.push('success'); outcome.resolve(value); },
      error(error) { calls.push('error'); outcome.reject(error); },
    });
    return { ...outcome, calls, socket: sockets.at(-1) };
  }

  function configureP12() {
    files.set(p12Path, Buffer.from('mock P12 bytes'));
    files.set(caPath, Buffer.from('mock CA bytes'));
    settings.set('certPath', p12Path);
    settings.set('keyPath', p12Path);
  }
  return {
    api, context, connect, configureP12, settings, files, directories, removals, fileSystem, failures, closes, parsedIdentities,
    manager: modules['./URLSessionManager'].URLSessionManager,
    newPluginManager: () => load(compileManager).URLSessionManager,
    newAppManager: () => load(compileAppManager).URLSessionManager,
    leaseCount: () => locks.size,
    setEncoder: (value) => { encoded = value; },
    setParseError: (value) => { parseError = value; },
  };
}

test('connect=true waits for open and settles once with the received protocol', async () => {
  const { api, connect, closes } = harness();
  const { promise, calls, socket } = connect(1);
  socket.accepted.resolve(true);
  await settleTurn();
  assert.deepEqual(calls, []);
  socket.emit('headerReceive', { 'Sec-WebSocket-Protocol': 'immich' });
  socket.emit('open', undefined, {});
  assert.equal(await promise, 'immich');
  socket.emit('open', undefined, {});
  assert.deepEqual(calls, ['success']);
  socket.emit('close', undefined, { code: 1000, reason: 'normal' });
  assert.deepEqual(closes, [[1, 1000, 'normal']]);
  assert.equal(socket.handlers.size, 0);
  api.disposeWebSockets();
});

test('connect=true followed by an error rejects the pending connect', async () => {
  const h = harness();
  h.configureP12();
  const { promise, calls, socket } = h.connect(1);
  const rejected = assert.rejects(promise, /TLS validation failure/);
  socket.accepted.resolve(true);
  await settleTurn();
  socket.emit('error', { code: 2300001, message: 'TLS validation failure' });
  await rejected;
  assert.deepEqual(calls, ['error']);
  assert.deepEqual(h.failures, []);
  assert.equal(socket.handlers.size, 0);
  assert.equal(socket.closes, 1);
  assert.deepEqual(h.removals, ['/cache/ws-p12-1/key.pem', '/cache/ws-p12-1/cert.pem', '/cache/ws-p12-1/.lease', '/cache/ws-p12-1']);
});

test('connect=true followed by close rejects the pending connect', async () => {
  const { connect, closes } = harness();
  const { promise, calls, socket } = connect(1);
  const rejected = assert.rejects(promise, /closed before opening/);
  socket.accepted.resolve(true);
  await settleTurn();
  socket.emit('close', undefined, { code: 1006, reason: 'peer closed' });
  await rejected;
  assert.deepEqual(calls, ['error']);
  assert.deepEqual(closes, []);
  assert.equal(socket.handlers.size, 0);
});

test('connect=true without open times out and releases native state', async () => {
  const h = harness();
  h.configureP12();
  const { promise, calls, socket } = h.connect(1, 100);
  const rejected = assert.rejects(promise, { code: 'WEBSOCKET_TIMEOUT' });
  socket.accepted.resolve(true);
  await rejected;
  socket.emit('open', undefined, {});
  assert.deepEqual(calls, ['error']);
  assert.equal(socket.handlers.size, 0);
  assert.equal(socket.closes, 1);
  assert.deepEqual(h.removals, ['/cache/ws-p12-1/key.pem', '/cache/ws-p12-1/cert.pem', '/cache/ws-p12-1/.lease', '/cache/ws-p12-1']);
});

test('explicit close cancels a pending native request even when connect returns true late', async () => {
  const h = harness();
  h.configureP12();
  const { promise, calls, socket } = h.connect(1);
  const rejected = assert.rejects(promise, { code: 'WEBSOCKET_CANCELLED' });
  await settleTurn();
  assert.equal(h.directories.size, 1);
  const close = deferred();
  h.api.closeWebSocket(1, 0, '', { success: close.resolve, error: close.reject });
  await close.promise;
  await rejected;
  socket.accepted.resolve(true);
  await settleTurn();
  socket.emit('open', undefined, {});
  assert.deepEqual(calls, ['error']);
  assert.equal(socket.handlers.size, 0);
  assert.equal(socket.closes, 2);
  assert.equal(h.directories.size, 0);
});

test('connect false, promise rejection and a subsequent runtime error clean up', async () => {
  const { connect, failures } = harness();
  const first = connect(1);
  const firstRejected = assert.rejects(first.promise, /returned false/);
  first.socket.accepted.resolve(false);
  await firstRejected;
  const second = connect(1);
  const secondRejected = assert.rejects(second.promise, /start rejected/);
  await settleTurn();
  second.socket.accepted.reject(new Error('start rejected'));
  await secondRejected;
  const third = connect(1);
  await settleTurn();
  third.socket.accepted.resolve(true);
  third.socket.emit('open', undefined, {});
  await third.promise;
  third.socket.emit('error', { code: 2300001, message: 'connection lost' });
  assert.equal(failures.length, 1);
  assert.equal(third.socket.handlers.size, 0);
  assert.equal(third.socket.closes, 1);
});

test('simultaneous P12 handshakes use separate PEMs and preserve native CA, skip and cookies', async () => {
  const { configureP12, connect, directories, files, settings, removals } = harness();
  configureP12();
  settings.set('cookies', JSON.stringify([{
    name: 'session', value: 'synthetic', domain: 'photos.example.test', path: '/', secure: true, httpOnly: true,
  }]));
  const withCa = connect(1);
  const withSkip = connect(2, 1000, new Map([['x-ohos-http-remote-validation', 'skip']]));
  await settleTurn();
  const first = withCa.socket.options.clientCert;
  const second = withSkip.socket.options.clientCert;
  assert.notEqual(first.keyPath, second.keyPath);
  assert.equal(withCa.socket.options.caPath, caPath);
  assert.equal(withSkip.socket.options.skipServerCertVerification, true);
  assert.equal(withSkip.socket.options.caPath, undefined);
  assert.equal(withCa.socket.options.header.Cookie, 'session=synthetic');
  assert.ok(files.has(first.keyPath));
  assert.ok(files.has(second.keyPath));
  withCa.socket.accepted.resolve(true);
  withSkip.socket.accepted.resolve(true);
  await settleTurn();
  assert.equal(directories.size, 2);
  withCa.socket.emit('open', undefined, {});
  await withCa.promise;
  assert.equal(files.has(first.keyPath), false);
  assert.equal(files.has(second.keyPath), true);
  const rejected = assert.rejects(withSkip.promise, /closed before opening/);
  withSkip.socket.emit('close', undefined, { code: 1006, reason: 'peer closed' });
  await rejected;
  assert.equal(directories.size, 0);
  assert.deepEqual(removals, [
    first.keyPath, first.certPath, '/cache/ws-p12-1/.lease', '/cache/ws-p12-1',
    second.keyPath, second.certPath, '/cache/ws-p12-2/.lease', '/cache/ws-p12-2',
  ]);
  assert.ok(files.has(p12Path));
  assert.ok(files.has(caPath));
});

test('cleans PEMs after short writes and after cancellation during export', async () => {
  const h = harness();
  h.configureP12();
  const write = h.fileSystem.writeSync;
  h.fileSystem.writeSync = function (fd, value) {
    const length = write.call(this, fd, value);
    return this.pathFor(fd).endsWith('/key.pem') ? length - 1 : length;
  };
  const first = h.connect(1);
  await assert.rejects(first.promise, /write was incomplete/);
  assert.equal(first.socket.target, undefined);
  assert.equal(h.directories.size, 0);
  assert.deepEqual(h.removals, ['/cache/ws-p12-1/key.pem', '/cache/ws-p12-1/cert.pem', '/cache/ws-p12-1/.lease', '/cache/ws-p12-1']);

  h.fileSystem.writeSync = function (fd, value) {
    const length = write.call(this, fd, value);
    return this.pathFor(fd).endsWith('/cert.pem') ? length - 1 : length;
  };
  await assert.rejects(h.connect(1).promise, /write was incomplete/);
  assert.equal(h.directories.size, 0);
  assert.deepEqual(h.removals.slice(4), ['/cache/ws-p12-2/cert.pem', '/cache/ws-p12-2/.lease', '/cache/ws-p12-2']);

  h.fileSystem.writeSync = write;
  const encoding = deferred();
  h.setEncoder(() => encoding.promise);
  const second = h.connect(1);
  const rejected = assert.rejects(second.promise, /engine detached/);
  h.api.disposeWebSockets();
  await rejected;
  encoding.resolve({ data: Uint8Array.of(1) });
  await settleTurn();
  assert.equal(second.socket.target, undefined);
  assert.equal(h.directories.size, 0);
});


async function openAndClose(h, headers = new Map(), target = url) {
  const connection = h.connect(1, 1000, headers, target);
  await settleTurn();
  connection.socket.accepted.resolve(true);
  connection.socket.emit('open', undefined, {});
  await connection.promise;
  connection.socket.emit('close', undefined, { code: 1000, reason: '' });
  return connection.socket.options;
}

test('reads P12 and password changes and removal on the same plugin instance', async () => {
  const h = harness();
  assert.equal((await openAndClose(h)).clientCert, undefined);
  h.configureP12();
  h.settings.set('keyPassword', 'mock-password-a');
  assert.ok((await openAndClose(h)).clientCert);
  h.files.set(p12Path, Buffer.from('replacement P12 bytes'));
  h.settings.set('keyPassword', 'mock-password-b');
  assert.ok((await openAndClose(h)).clientCert);
  assert.deepEqual(h.parsedIdentities, [
    ['mock P12 bytes', 'mock-password-a'], ['replacement P12 bytes', 'mock-password-b'],
  ]);
  h.settings.delete('keyPath');
  await assert.rejects(h.connect(1).promise, /configuration is incomplete/);
  h.settings.set('keyPath', p12Path);
  h.files.delete(p12Path);
  await assert.rejects(h.connect(1).promise, /13900002/);
  assert.ok(h.files.has(caPath));
  assert.equal(h.settings.get('certPath'), p12Path);
  h.files.set(p12Path, Buffer.from('unreadable package'));
  h.setParseError(new Error('synthetic PKCS12 parse error'));
  await assert.rejects(h.connect(1).promise, /synthetic PKCS12 parse error/);
  assert.ok(h.files.has(caPath));
  for (const key of ['certPath', 'keyPath', 'keyPassword']) h.settings.delete(key);
  assert.equal((await openAndClose(h)).clientCert, undefined);
  assert.equal(h.directories.size, 0);
});

function authCookies(token) {
  return [
    ['immich_access_token', token],
    ['immich_is_authenticated', 'true'],
    ['immich_auth_type', 'password'],
  ].map(([name, value]) => ({
    name, value, domain: 'photos.example.test', path: '/', secure: true, httpOnly: true,
  }));
}

test('reads current shared headers and cookies on reconnect and after logout', async () => {
  const h = harness();
  const explicit = new Map([['Cookie', 'theme=night'], ['Authorization', 'Bearer reverse-proxy']]);
  const readCookie = (options) => options.header.Cookie ?? options.header.cookie;
  h.settings.set('serverUrls', JSON.stringify(['https://photos.example.test']));
  h.settings.set('requestHeaders', JSON.stringify({ 'X-Version': 'stored-a', 'X-Removed': 'old' }));
  h.settings.set('cookies', JSON.stringify(authCookies('account-a')));
  const initial = await openAndClose(h, explicit);
  assert.equal(initial.header['x-version'], 'stored-a');
  assert.match(readCookie(initial), /immich_access_token=account-a/);

  h.settings.set('requestHeaders', JSON.stringify({ 'X-Version': 'stored-b' }));
  h.settings.set('cookies', JSON.stringify(authCookies('account-b')));
  const switched = await openAndClose(h, explicit);
  assert.equal(switched.header['x-version'], 'stored-b');
  assert.equal(switched.header['x-removed'], undefined);
  assert.equal(switched.header.authorization, 'Bearer reverse-proxy');
  assert.equal(readCookie(switched),
    'theme=night; immich_access_token=account-b; immich_is_authenticated=true; immich_auth_type=password');

  h.settings.set('serverUrls', '[]');
  h.settings.set('cookies', '[]');
  h.settings.set('authToken', 'leftover-legacy-token');
  const beforeLogoutHandshake = [...h.settings];
  const loggedOut = await openAndClose(h, explicit);
  assert.equal(readCookie(loggedOut), 'theme=night');
  assert.equal(loggedOut.header.authorization, 'Bearer reverse-proxy');
  assert.deepEqual([...h.settings], beforeLogoutHandshake);
});

test('preserves explicit proxy headers and uses cookie domain, path and Secure attributes', async () => {
  const h = harness();
  h.settings.set('serverUrls', JSON.stringify(['https://listed.example.test']));
  h.settings.set('requestHeaders', JSON.stringify({ authorization: 'Bearer stored', 'x-proxy': 'stored' }));
  h.settings.set('cookies', JSON.stringify(authCookies('jar-token').map((cookie) => ({ ...cookie, path: '/socket' }))));
  const explicit = new Map([
    ['Cookie', 'theme=night; immich_access_token=proxy-value'],
    ['Authorization', 'Bearer proxy-value'],
    ['X-Proxy', 'explicit'],
  ]);
  const matching = await openAndClose(h, explicit, 'wss://cdn.photos.example.test:8443/socket/events');
  assert.equal(matching.header.authorization, 'Bearer proxy-value');
  assert.equal(matching.header['x-proxy'], 'explicit');
  assert.equal(matching.header.Cookie,
    `${explicit.get('Cookie')}; immich_access_token=jar-token; immich_is_authenticated=true; immich_auth_type=password`);

  for (const target of ['wss://other.example.test/socket', 'wss://photos.example.test/socket-other', 'ws://photos.example.test/socket']) {
    const options = await openAndClose(h, explicit, target);
    assert.equal(options.header.cookie, explicit.get('Cookie'));
    assert.equal(options.header.authorization, explicit.get('Authorization'));
  }
});

test('reads legacy cookies without writing, and modern empty cookies suppress them', async () => {
  for (const [key, value] of [['authToken', 'legacy'], ['authCookie', 'immich_access_token=legacy']]) {
    const h = harness();
    h.settings.set('serverUrls', JSON.stringify(['https://photos.example.test']));
    h.settings.set(key, value);
    const original = [...h.settings];
    assert.match((await openAndClose(h)).header.Cookie, /immich_access_token=legacy/);
    assert.deepEqual([...h.settings], original);
    h.settings.set('cookies', '[]');
    assert.equal((await openAndClose(h)).header.Cookie, undefined);
    h.settings.set('cookies', '');
    assert.equal((await openAndClose(h)).header.Cookie, undefined);
  }
});

test('close timeout retries abort and resolves the Pigeon result once despite a late native reply', async () => {
  for (const lateFailure of [false, true]) {
    const h = harness();
    const connection = h.connect(1);
    await settleTurn();
    connection.socket.accepted.resolve(true);
    connection.socket.emit('open', undefined, {});
    await connection.promise;
    connection.socket.closeReply = deferred();
    const close = deferred();
    const answers = [];
    h.api.closeWebSocket(1, 1000, '', {
      success() { answers.push('success'); close.resolve(); },
      error(error) { answers.push(error.code); close.reject(error); },
    });
    await assert.rejects(close.promise, { code: 'WEBSOCKET_CLOSE_TIMEOUT' });
    assert.equal(connection.socket.closes, 2);
    if (lateFailure) connection.socket.closeReply.reject(new Error('late mock error'));
    else connection.socket.closeReply.resolve(true);
    await settleTurn();
    assert.deepEqual(answers, ['WEBSOCKET_CLOSE_TIMEOUT']);
    assert.equal(connection.socket.closes, 2);
    assert.equal(connection.socket.handlers.size, 0);
  }
});

test('reaper skips an active lease and unmarked directories, and deletes an orphan with an unlocked lease', async () => {
  const h = harness();
  h.configureP12();
  const active = h.connect(1);
  await settleTurn();
  const key = active.socket.options.clientCert.keyPath;
  const orphan = '/cache/ws-p12-orphan';
  const legacy = '/cache/ws-p12-legacy';
  h.directories.add(orphan);
  h.directories.add(legacy);
  h.files.set(orphan + '/.lease', Buffer.alloc(0));
  h.files.set(orphan + '/key.pem', Buffer.from('mock orphan'));
  h.files.set(orphan + '/cert.pem', Buffer.from('mock orphan'));
  h.files.set(legacy + '/key.pem', Buffer.from('mock old-format file'));
  h.manager.reapAbandonedWebSocketCredentials({ cacheDir: '/cache' });
  assert.ok(h.files.has(key));
  assert.ok(h.files.has(legacy + '/key.pem'));
  assert.equal(h.directories.has(orphan), false);
  assert.deepEqual(h.removals, [orphan + '/key.pem', orphan + '/cert.pem', orphan + '/.lease', orphan]);
  active.socket.accepted.resolve(true);
  active.socket.emit('open', undefined, {});
  await active.promise;
  assert.equal(h.files.has(key), false);
  active.socket.emit('close', undefined, { code: 1000, reason: '' });
});

test('scan interleaved with lease creation and publication never touches the new handshake', async () => {
  const h = harness();
  h.configureP12();
  const open = h.fileSystem.openSync;
  const rename = h.fileSystem.renameSync;
  const stages = [];
  h.fileSystem.openSync = function (path, flags) {
    const file = open.call(this, path, flags);
    if (path.endsWith('/.lease.pending')) {
      stages.push('created');
      assert.equal(h.leaseCount(), 0);
      h.manager.reapAbandonedWebSocketCredentials({ cacheDir: '/cache' });
      assert.ok(h.files.has(path));
    }
    return file;
  };
  h.fileSystem.renameSync = function (source, destination) {
    rename.call(this, source, destination);
    stages.push('published');
    assert.equal(h.leaseCount(), 1);
    h.manager.reapAbandonedWebSocketCredentials({ cacheDir: '/cache' });
    assert.ok(h.files.has(destination));
    assert.deepEqual(h.removals, []);
  };

  assert.ok((await openAndClose(h)).clientCert);
  assert.deepEqual(stages, ['created', 'published']);
  assert.equal(h.leaseCount(), 0);
  assert.equal(h.directories.size, 0);
});

test('releases the lease after publication and unlink errors and allows a later scan to retry', async () => {
  const h = harness();
  h.configureP12();
  const rename = h.fileSystem.renameSync;
  h.fileSystem.renameSync = () => { throw new Error('synthetic lease publication error'); };
  await assert.rejects(h.connect(1).promise, /lease publication error/);
  assert.equal(h.directories.size, 0);
  assert.equal(h.leaseCount(), 0);
  h.fileSystem.renameSync = rename;

  const unlink = h.fileSystem.unlinkSync;
  let first = true;
  h.fileSystem.unlinkSync = function (path) {
    if (first && path.endsWith('/key.pem')) {
      first = false;
      throw Object.assign(new Error('synthetic permission error'), { code: 13900012 });
    }
    unlink.call(this, path);
  };
  const options = await openAndClose(h);
  const key = options.clientCert.keyPath;
  const directory = key.slice(0, -'/key.pem'.length);
  assert.ok(h.files.has(key));
  assert.ok(h.files.has(directory + '/.lease'));
  assert.equal(h.leaseCount(), 0);
  h.manager.reapAbandonedWebSocketCredentials({ cacheDir: '/cache' });
  assert.equal(h.files.has(key), false);
  assert.equal(h.directories.size, 0);
  assert.equal(h.leaseCount(), 0);
});


function httpCookies(manager, context, target) {
  const options = {};
  manager.applyToOptions(context, options, target);
  return options.header.Cookie ?? options.header.cookie ?? '';
}

function storedCookies(h) {
  return JSON.parse(h.settings.get('cookies'));
}

function writeScopedCookies(manager, context) {
  manager.updateFromResponse(context, 'https://photos.example.test/library/index?test=1', { 'Set-Cookie': [
    'only=direct; Secure',
    'shared=domain; Domain=.EXAMPLE.TEST; Secure',
    'defaulted=secure; Path=not-absolute; Secure',
    'foreign=rejected; Domain=notexample.test; Secure',
  ] });
}

test('host-only, Domain, default Path and legacy matching agree on HTTP and WSS', async () => {
  const h = harness();
  h.settings.set('cookies', JSON.stringify([{
    name: 'legacy', value: 'preserved', domain: 'photos.example.test', path: '/library',
    secure: true, httpOnly: false,
  }]));
  writeScopedCookies(h.manager, h.context);
  const jar = storedCookies(h);
  assert.equal(jar.find((cookie) => cookie.name === 'only').hostOnly, true);
  assert.equal(jar.find((cookie) => cookie.name === 'shared').hostOnly, false);
  assert.equal(jar.find((cookie) => cookie.name === 'shared').domain, 'example.test');
  assert.equal(jar.find((cookie) => cookie.name === 'defaulted').path, '/library');
  assert.equal(jar.find((cookie) => cookie.name === 'legacy').hostOnly, undefined);
  assert.ok(!jar.some((cookie) => cookie.name === 'foreign'));

  for (const [host, path, expected] of [
    ['photos.example.test', '/library', 'legacy=preserved; only=direct; shared=domain; defaulted=secure'],
    ['child.photos.example.test', '/library/item', 'legacy=preserved; shared=domain'],
    ['photos.example.test', '/library-other', ''],
    ['notexample.test', '/library/item', ''],
  ]) {
    assert.equal(httpCookies(h.manager, h.context, `https://${host}${path}`), expected);
    const options = await openAndClose(h, new Map(), `wss://${host}${path}`);
    assert.equal(options.header.Cookie ?? '', expected);
  }
  const plain = await openAndClose(h, new Map(), 'ws://photos.example.test/library/item');
  assert.equal(plain.header.Cookie, undefined);
  assert.equal(httpCookies(h.manager, h.context, 'http://photos.example.test/library/item'), '');
});

test('rejects non-matching Domain and IP suffixes and derives root or directory defaults', () => {
  const h = harness();
  for (const [target, value] of [
    ['https://127.0.0.1/login', 'bad=ip-suffix; Domain=0.0.1'],
    ['https://photos.example.test/path/', 'default=directory'],
    ['https://photos.example.test/one', 'root=path'],
    ['https://photos.example.test', 'bare=path; Domain='],
    ['https://photos.example.test/path/next', 'explicit=path; Path=/override'],
  ]) {
    h.manager.updateFromResponse(h.context, target, { 'Set-Cookie': value });
  }
  const jar = storedCookies(h);
  assert.ok(!jar.some((cookie) => cookie.name === 'bad'));
  assert.deepEqual(jar.map(({name, path, hostOnly}) => [name, path, hostOnly]), [
    ['default', '/path', true], ['root', '/', true], ['bare', '/', true], ['explicit', '/override', true],
  ]);
});

test('app-to-plugin and plugin-to-app readers preserve the persisted scope', { skip: !compileAppManager }, async () => {
  const h = harness();
  writeScopedCookies(h.newAppManager(), h.context);
  const options = await openAndClose(h, new Map(), 'wss://child.photos.example.test/library/item');
  assert.equal(options.header.Cookie, 'shared=domain');
  assert.equal(httpCookies(h.manager, h.context, 'https://photos.example.test/library/item'),
    'only=direct; shared=domain; defaulted=secure');

  h.manager.updateFromResponse(h.context, 'https://photos.example.test/library/index', { 'Set-Cookie': [
    'fromPlugin=direct; Secure', 'fromPluginDomain=shared; Domain=.photos.example.test; Secure',
  ] });
  const app = h.newAppManager();
  assert.equal(httpCookies(app, h.context, 'https://child.photos.example.test/library/item'),
    'shared=domain; fromPluginDomain=shared');
  assert.equal(httpCookies(app, h.context, 'https://photos.example.test/library-other'), '');
  assert.equal(httpCookies(app, h.context, 'https://photos.example.test/library/item'),
    'only=direct; shared=domain; defaulted=secure; fromPlugin=direct; fromPluginDomain=shared');
});

for (const side of ['plugin', 'app']) {
  test(`${side} auth sync preserves source and equal peer scope, copies to missing peers, and supports account changes`,
    { skip: side === 'app' && !compileAppManager }, async () => {
      const h = harness();
      const writer = side === 'app' ? h.newAppManager() : h.manager;
      const primary = 'https://photos.example.test';
      const peer = 'https://remote.example.net';
      const other = 'https://local.example.org';
      const servers = [primary, peer, other];
      h.settings.set('serverUrls', JSON.stringify(servers));
      h.settings.set('cookies', JSON.stringify([{
        name: 'immich_access_token', value: 'source-token', domain: 'remote.example.net',
        path: '/peer', hostOnly: true, secure: true, httpOnly: true,
      }]));
      writer.updateFromResponse(h.context, primary + '/auth/login',
        { 'Set-Cookie': 'immich_access_token=source-token; Secure; HttpOnly' });
      const identity = (host) => storedCookies(h).find((cookie) =>
        cookie.name === 'immich_access_token' && cookie.domain === host);
      assert.deepEqual([identity('photos.example.test').path, identity('photos.example.test').hostOnly], ['/auth', true]);
      assert.deepEqual([identity('remote.example.net').path, identity('remote.example.net').hostOnly], ['/peer', true]);
      assert.deepEqual([identity('local.example.org').path, identity('local.example.org').hostOnly], ['/', false]);
      assert.equal((await openAndClose(h, new Map(), 'wss://local.example.org/socket')).header.Cookie,
        'immich_access_token=source-token');

      writer.setRequestHeaders(h.context, new Map(), servers, 'new-account');
      const auth = storedCookies(h);
      assert.equal(auth.length, 9);
      assert.ok(auth.every((cookie) => cookie.path === '/' && cookie.hostOnly === false && cookie.value !== 'source-token'));
      assert.match((await openAndClose(h, new Map(), 'wss://remote.example.net/socket')).header.Cookie, /immich_access_token=new-account/);

      writer.setRequestHeaders(h.context, new Map(), [], null);
      assert.equal(storedCookies(h).length, 0);
      assert.equal((await openAndClose(h, new Map(), 'wss://remote.example.net/socket')).header.Cookie, undefined);
    });
}

test('sync does not select or delete a parent host-only token on a configured child host', async () => {
  const h = harness();
  h.settings.set('serverUrls', JSON.stringify(['https://child.photos.example.test', 'https://remote.example.net']));
  h.settings.set('cookies', JSON.stringify([{
    name: 'immich_access_token', value: 'parent-only', domain: 'photos.example.test',
    path: '/', hostOnly: true, secure: true, httpOnly: true,
  }]));
  h.manager.updateFromResponse(h.context, 'https://child.photos.example.test/login',
    { 'Set-Cookie': 'immich_auth_type=password; Secure' });
  const cookies = storedCookies(h);
  const tokens = cookies.filter((cookie) => cookie.name === 'immich_access_token');
  assert.equal(tokens.length, 1);
  assert.equal(tokens[0].domain, 'photos.example.test');
  assert.equal(tokens[0].hostOnly, true);
  assert.ok(cookies.some((cookie) => cookie.domain === 'remote.example.net' && cookie.name === 'immich_auth_type'));
});


for (const side of ['plugin', 'app']) {
  test(`${side} old worker merges ordinary response cookies into current shared auth after logout or account switch`,
    { skip: !compileAppManager }, async () => {
      for (const nextToken of [null, 'account-b']) {
        const h = harness();
        const writer = side === 'plugin' ? h.newAppManager() : h.newPluginManager();
        const worker = side === 'plugin' ? h.newPluginManager() : h.newAppManager();
        const servers = ['https://photos.example.test', 'https://remote.example.net'];
        writer.setRequestHeaders(h.context, new Map(), servers, 'account-a');
        assert.match(httpCookies(worker, h.context, servers[0] + '/api'), /immich_access_token=account-a/);

        writer.setRequestHeaders(h.context, new Map(), nextToken ? servers : [], nextToken);
        writer.updateFromResponse(h.context, servers[0] + '/api', { 'Set-Cookie': 'fresh=from-writer; Path=/' });
        worker.updateFromResponse(h.context, servers[0] + '/api', { 'Set-Cookie': 'late=ordinary; Path=/' });
        const stored = storedCookies(h);
        assert.ok(!stored.some((cookie) => cookie.value === 'account-a'));
        assert.ok(stored.some((cookie) => cookie.name === 'fresh' && cookie.value === 'from-writer'));
        assert.ok(stored.some((cookie) => cookie.name === 'late' && cookie.value === 'ordinary'));
        const tokens = stored.filter((cookie) => cookie.name === 'immich_access_token').map((cookie) => cookie.value);
        assert.deepEqual(tokens, nextToken ? [nextToken, nextToken] : []);
        const options = await openAndClose(h);
        assert.equal(options.header.Cookie?.includes('immich_access_token='), nextToken !== null);
      }
    });

  test(`${side} only syncs received auth names and a child deletion removes the token from the parent and third address`,
    { skip: side === 'app' && !compileAppManager }, async () => {
      const h = harness();
      const writer = side === 'app' ? h.newAppManager() : h.newPluginManager();
      const parent = 'https://photos.example.test';
      const child = 'https://child.photos.example.test';
      const third = 'https://remote.example.net';
      writer.setRequestHeaders(h.context, new Map(), [parent, child, third], 'old-peer-token');
      writer.updateFromResponse(h.context, child + '/auth/login',
        { 'Set-Cookie': 'immich_auth_type=updated; Secure' });
      const before = storedCookies(h).filter((cookie) => cookie.name === 'immich_access_token');
      assert.equal(before.length, 3);
      assert.ok(before.every((cookie) => cookie.value === 'old-peer-token'));

      writer.updateFromResponse(h.context, child + '/auth/logout', {
        'Set-Cookie': 'immich_access_token=old-peer-token; Path=/; Max-Age=0; Expires=Wed, 01 Jan 2040 00:00:00 GMT; Secure',
      });
      const after = storedCookies(h);
      assert.ok(!after.some((cookie) => cookie.name === 'immich_access_token'));
      assert.ok(after.some((cookie) => cookie.name === 'immich_auth_type' && cookie.value === 'updated'));
      for (const target of [parent, child, third]) {
        const options = await openAndClose(h, new Map(), target.replace('https:', 'wss:') + '/socket');
        assert.ok(!options.header.Cookie?.includes('immich_access_token='));
      }
    });
}


for (const side of ['plugin', 'app']) {
  const setRoot = 'immich_access_token=new-root; Path=/; Secure';
  const removeLegacy = 'immich_access_token=; Path=/legacy; Max-Age=0; Secure';
  const removeRoot = 'immich_access_token=; Path=/; Max-Age=0; Secure';
  for (const [name, setCookies, keepRoot] of [
    ['root set before legacy-path deletion', [setRoot, removeLegacy], true],
    ['legacy-path deletion before root set', [removeLegacy, setRoot], true],
    ['root set then same-path deletion', [setRoot, removeRoot], false],
  ]) {
    test(`${side} keeps the correct token for ${name}`, { skip: side === 'app' && !compileAppManager }, async () => {
      const h = harness();
      const manager = side === 'app' ? h.newAppManager() : h.newPluginManager();
      const parent = 'https://photos.example.test';
      const source = 'https://child.photos.example.test';
      const peer = 'https://remote.example.net';
      const hosts = ['child.photos.example.test', 'photos.example.test', 'remote.example.net'];
      manager.setRequestHeaders(h.context, new Map(), [source, parent, peer], 'old-peer-token');
      manager.updateFromResponse(h.context, source + '/auth', { 'Set-Cookie': setCookies });

      const stored = storedCookies(h).filter((cookie) => cookie.name === 'immich_access_token');
      if (keepRoot) {
        assert.deepEqual(stored.map(({ domain, path, hostOnly, value }) => [domain, path, hostOnly, value]), [
          [hosts[0], '/', true, 'new-root'],
          [hosts[1], '/', false, 'new-root'],
          [hosts[2], '/', false, 'new-root'],
        ]);
      } else {
        assert.deepEqual(stored, []);
      }
      for (const host of hosts) {
        const { header } = await openAndClose(h, new Map(), `wss://${host}/socket`);
        const tokens = (header.Cookie ?? '').split('; ').filter((value) => value.startsWith('immich_access_token='));
        assert.deepEqual([...new Set(tokens)], keepRoot ? ['immich_access_token=new-root'] : []);
      }
    });
  }
}
