const fs = require('node:fs');
const path = require('node:path');
const net = require('node:net');
const dgram = require('node:dgram');
const crypto = require('node:crypto');
const { spawn } = require('node:child_process');
const assert = require('node:assert/strict');

// Usage: node test-real-cores.cjs <native.exe> <mihomo-1.19.19.exe> <mihomo-1.19.33.exe> <new-output-directory>
// Isolated named pipes, localhost DNS, private files; TUN remains disabled.
assert.equal(process.argv.length, 6, 'Four absolute paths are required');
for (const value of process.argv.slice(2)) assert(path.isAbsolute(value), 'Paths must be absolute');
const [worker, oldCore, newCore, root] = process.argv.slice(2);
for (const file of [worker, oldCore, newCore]) assert(fs.statSync(file).isFile(), 'Expected an executable file');
assert(!fs.existsSync(root), 'Output directory must not already exist');
const sha = file => crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');
const json = (file, value) => fs.writeFileSync(file, JSON.stringify(value, null, 2));
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
let testPipeSDDL;

async function command(exe, args, timeout = 150000) {
  return new Promise((resolve, reject) => {
    const child = spawn(exe, args, { windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] });
    let stdout = '', stderr = '';
    child.stdout.on('data', c => { stdout += c; });
    child.stderr.on('data', c => { stderr += c; });
    const timer = setTimeout(() => { child.kill(); reject(new Error('Command timeout: ' + args[0])); }, timeout);
    child.once('error', error => { clearTimeout(timer); reject(error); });
    child.once('close', code => {
      clearTimeout(timer);
      if (code !== 0) reject(new Error('Command failed (' + code + '): ' + args.join(' ') + '\n' + stdout + stderr));
      else resolve({ code, stdout, stderr });
    });
  });
}

function rpc(pipe, url, method = 'GET', body) {
  return new Promise((resolve, reject) => {
    const socket = net.createConnection(pipe);
    let response = Buffer.alloc(0);
    socket.setTimeout(5000, () => socket.destroy(new Error('Pipe timeout: ' + url)));
    socket.once('connect', () => {
      const payload = body === undefined ? '' : JSON.stringify(body);
      socket.write(method + ' ' + url + ' HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: ' + Buffer.byteLength(payload) + '\r\n\r\n' + payload);
    });
    socket.on('data', chunk => { response = Buffer.concat([response, chunk]); });
    socket.once('error', reject);
    socket.once('end', () => {
      try {
        const split = response.indexOf('\r\n\r\n');
        assert(split >= 0, 'Invalid HTTP response');
        const headers = response.subarray(0, split).toString();
        const code = Number(headers.split(' ')[1]);
        let data = response.subarray(split + 4);
        if (/transfer-encoding: chunked/i.test(headers)) {
          let offset = 0; const chunks = [];
          for (;;) {
            const end = data.indexOf('\r\n', offset);
            const size = parseInt(data.subarray(offset, end).toString(), 16);
            if (!size) break;
            offset = end + 2; chunks.push(data.subarray(offset, offset + size)); offset += size + 2;
          }
          data = Buffer.concat(chunks);
        }
        if (code < 200 || code >= 300) throw new Error('HTTP ' + code + ': ' + data.toString());
        resolve(data.length ? JSON.parse(data.toString()) : {});
      } catch (error) { reject(error); }
    });
  });
}

async function udpSocket() {
  const socket = dgram.createSocket('udp4');
  await new Promise((resolve, reject) => { socket.once('error', reject); socket.bind(0, '127.0.0.1', resolve); });
  return socket;
}

async function fakeDNS() {
  const server = await udpSocket(); let queries = 0;
  server.on('message', (message, remote) => {
    try {
      queries++;
      let end = 12;
      while (message[end]) end += message[end] + 1;
      end += 5;
      const question = message.subarray(12, end);
      const type = message.readUInt16BE(end - 4);
      const header = Buffer.alloc(12);
      message.copy(header, 0, 0, 2);
      header.writeUInt16BE(0x8180, 2); header.writeUInt16BE(1, 4);
      header.writeUInt16BE(type === 1 ? 1 : 0, 6);
      const answer = Buffer.from([0xc0, 0x0c, 0, 1, 0, 1, 0, 0, 0, 30, 0, 4, 203, 0, 113, 25]);
      server.send(Buffer.concat([header, question, ...(type === 1 ? [answer] : [])]), remote.port, remote.address);
    } catch (error) { server.close(); }
  });
  return { server, port: server.address().port, count: () => queries };
}

async function dnsQuery(port, domain) {
  const socket = await udpSocket();
  try {
    const header = Buffer.alloc(12); header.writeUInt16BE(crypto.randomInt(1, 65535), 0);
    header.writeUInt16BE(0x0100, 2); header.writeUInt16BE(1, 4);
    const labels = domain.split('.').map(s => Buffer.concat([Buffer.from([s.length]), Buffer.from(s)]));
    const request = Buffer.concat([header, ...labels, Buffer.from([0, 0, 1, 0, 1])]);
    const response = await new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error('DNS query timed out')), 5000);
      socket.once('message', b => { clearTimeout(timer); resolve(b); });
      socket.once('error', error => { clearTimeout(timer); reject(error); });
      socket.send(request, port, '127.0.0.1');
    });
    assert.equal(response.readUInt16BE(0), header.readUInt16BE(0), 'DNS ID mismatch');
    const skipName = start => {
      let offset = start;
      for (;;) { const n = response[offset]; if (n === 0) return offset + 1; if ((n & 0xc0) === 0xc0) return offset + 2; offset += n + 1; }
    };
    let offset = skipName(12) + 4; const addresses = [];
    for (let n = 0; n < response.readUInt16BE(6); n++) {
      offset = skipName(offset);
      const type = response.readUInt16BE(offset), size = response.readUInt16BE(offset + 8);
      offset += 10;
      if (type === 1 && size === 4) addresses.push([...response.subarray(offset, offset + 4)].join('.'));
      offset += size;
    }
    assert(addresses.length, 'No A answer: ' + domain);
    return addresses;
  } finally { socket.close(); }
}

async function runVersion(version, core) {
  const dir = path.join(root, version + '-' + crypto.randomUUID());
  const runtime = path.join(dir, 'runtime'), data = path.join(dir, 'data');
  fs.mkdirSync(path.join(runtime, 'providers'), { recursive: true }); fs.mkdirSync(data);
  fs.writeFileSync(path.join(runtime, 'providers', 'local.yaml'), "payload:\n  - DOMAIN,provider.fixture.test\n");
  const upstream = await fakeDNS();
  const free = await udpSocket(); const dnsPort = free.address().port; free.close();
  const pipeName = 'SteamBypassTest-' + crypto.randomUUID(), pipe = '\\\\.\\pipe\\' + pipeName;
  const target = 'download.steam.fixture.test', baseline = 'baseline.fixture.test', added = 'user-added.fixture.test';
  const makeYAML = userAdded => `mixed-port: 0
external-controller: ''
external-controller-pipe: '${pipe}'
allow-lan: false
mode: rule
log-level: info
ipv6: false
find-process-mode: 'off'
tun:
  enable: false
  route-exclude-address:
  - '203.0.113.40/32'
${userAdded ? "  - '203.0.113.42/32'\n" : ''}dns:
  enable: true
  listen: '127.0.0.1:${dnsPort}'
  ipv6: false
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  fake-ip-filter-mode: blacklist
  fake-ip-filter:
  - '${baseline}'
${userAdded ? "  - '" + added + "'\n" : ''}  nameserver:
  - 'udp://127.0.0.1:${upstream.port}'
  default-nameserver:
  - '127.0.0.1'
proxies: []
proxy-groups: []
rule-providers:
  local:
    type: file
    behavior: classical
    format: yaml
    path: './providers/local.yaml'
rules:
- RULE-SET,local,DIRECT
- MATCH,DIRECT
`;
  const sourcePath = path.join(runtime, 'clash-verge.yaml');
  const original = makeYAML(false); fs.writeFileSync(sourcePath, original);
  json(path.join(data, 'settings.json'), { base: runtime, work: data, pipeName, core, instanceId: crypto.randomUUID(), engine: '4.2.0', flushSystemDns: false });
  json(path.join(data, 'baseline.json'), { script: '', base: original, live: original });
  json(path.join(data, 'manifest.json'), { domains: [target, baseline], cidrs: ['203.0.113.41/32', '203.0.113.40/32'] });
  const out = fs.openSync(path.join(dir, 'core.stdout.log'), 'w'), err = fs.openSync(path.join(dir, 'core.stderr.log'), 'w');
  const child = spawn(core, ['-d', runtime, '-f', sourcePath], { windowsHide: true,
    env: { ...process.env, LISTEN_NAMEDPIPE_SDDL: testPipeSDDL }, stdio: ['ignore', out, err] });
  fs.closeSync(out); fs.closeSync(err);
  let result;
  try {
    let ready = false, last;
    for (let i = 0; i < 100; i++) {
      if (child.exitCode !== null) throw new Error('Core exited before API ready: ' + child.exitCode);
      try { await rpc(pipe, '/version'); ready = true; break; } catch (e) { last = e; await sleep(100); }
    }
    if (!ready) throw last;
    const liveVersion = await rpc(pipe, '/version'); assert(liveVersion.version.includes(version), JSON.stringify(liveVersion));
    const initial = await rpc(pipe, '/configs'); assert.equal(initial.tun.enable, false);
    // The API may listen before the asynchronous DNS listener is bound.
    // Retry only this startup readiness probe; later assertions are single calls.
    let fakeBefore, dnsReadyAttempts = 0;
    for (; dnsReadyAttempts < 3; dnsReadyAttempts++) {
      try { fakeBefore = await dnsQuery(dnsPort, target); break; }
      catch (error) { if (dnsReadyAttempts === 2) throw error; await sleep(100); }
    }
    assert(fakeBefore.every(x => x.startsWith('198.18.')));
    const baselineBefore = await dnsQuery(dnsPort, baseline); assert.deepEqual(baselineBefore, ['203.0.113.25']);
    const probe = await command(worker, ['--probe-controller', path.join(data, 'settings.json'), path.join(dir, 'probe-result.json')]);
    await command(worker, ['--capture-live', '--dir', data]);
    const reload = await command(worker, ['--reload', '--dir', data]);
    const after = await rpc(pipe, '/configs');
    assert.equal(after.tun.enable, false); assert(after.tun['route-exclude-address'].includes('203.0.113.40/32'));
    assert(after.tun['route-exclude-address'].includes('203.0.113.41/32'));
    const realAfter = await dnsQuery(dnsPort, target); assert.deepEqual(realAfter, ['203.0.113.25']);
    const providers = await rpc(pipe, '/providers/rules');
    assert(providers.providers.local.ruleCount === 1, JSON.stringify(providers));
    assert.equal(fs.readFileSync(sourcePath, 'utf8'), original, 'Native command rewrote runtime source');
    const userYAML = makeYAML(true); fs.writeFileSync(sourcePath, userYAML);
    await command(worker, ['--reload', '--dir', data]);
    const withUser = await rpc(pipe, '/configs'); assert(withUser.tun['route-exclude-address'].includes('203.0.113.42/32'));
    const userBeforeRemove = await dnsQuery(dnsPort, added); assert.deepEqual(userBeforeRemove, ['203.0.113.25']);
    const removal = await command(worker, ['--remove-live', '--dir', data]);
    const removed = await rpc(pipe, '/configs'); assert.equal(removed.tun.enable, false);
    assert.deepEqual([...removed.tun['route-exclude-address']].sort(), ['203.0.113.40/32', '203.0.113.42/32']);
    const fakeRemoved = await dnsQuery(dnsPort, target); assert(fakeRemoved.every(x => x.startsWith('198.18.')));
    assert.deepEqual(await dnsQuery(dnsPort, baseline), ['203.0.113.25']);
    assert.deepEqual(await dnsQuery(dnsPort, added), ['203.0.113.25']);
    const providersRemoved = await rpc(pipe, '/providers/rules'); assert.equal(providersRemoved.providers.local.ruleCount, 1);
    assert.equal(fs.readFileSync(sourcePath, 'utf8'), userYAML, 'Native removal rewrote runtime source');
    assert.equal(await rpc(pipe, '/configs').then(x => x.mode), 'rule');
    result = { ok: true, version: liveVersion, coreSha256: sha(core), nativeSha256: sha(worker), pipeName, corePid: child.pid, tunEnabledThroughout: false,
      fakeBefore, realAfter, fakeRemoved, dnsReadyAttempts: dnsReadyAttempts + 1, relativeFileProviderRuleCount: 1, baselineAndUserCidrsPreserved: true, baselineAndUserFiltersPreserved: true,
      runtimeSourceUnchangedByNative: true, upstreamQueries: upstream.count(), testedNativeCommands: ['--probe-controller', '--capture-live', '--reload', '--remove-live'],
      limitations: ['No real TUN adapter or Windows routes were created.', 'SSH file-key alias parsing was not tested.', 'Custom pipe fixture does not exercise production service directory discovery.'],
      commandOutput: { probe, reload, removal } };
    json(path.join(dir, 'result.json'), result);
    return result;
  } catch (error) {
    json(path.join(dir, 'result.json'), { ok: false, version, error: String(error.stack || error), nativeSha256: sha(worker), corePid: child.pid });
    throw error;
  } finally {
    upstream.server.close();
    if (child.exitCode === null) { child.kill(); await new Promise(resolve => child.once('exit', resolve)); }
  }
}

(async () => {
  fs.mkdirSync(root, { recursive: true });
  const powershell = path.join(process.env.SystemRoot, 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe');
  const sid = (await command(powershell, ['-NoProfile', '-NonInteractive', '-Command', '[Security.Principal.WindowsIdentity]::GetCurrent().User.Value'])).stdout.trim();
  assert(/^S-1-5-21-[0-9-]+$/.test(sid), 'Cannot identify fixture pipe owner');
  testPipeSDDL = 'D:P(A;;GA;;;' + sid + ')';

  const results = [];
  for (const [version, core] of [['1.19.19', oldCore], ['1.19.33', newCore]]) {

    console.log('Starting isolated real-core test ' + version);
    results.push(await runVersion(version, core));
    console.log('Passed isolated real-core test ' + version);
  }
  json(path.join(root, 'result.json'), { ok: true, nativeSha256: sha(worker), results });
})().catch(error => {
  json(path.join(root, 'result.json'), { ok: false, nativeSha256: fs.existsSync(worker) ? sha(worker) : null, error: String(error.stack || error) });
  console.error(error.stack || error); process.exitCode = 1;
});
