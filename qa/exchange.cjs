'use strict';

// One short-lived process per barrier. Only the QA target's synthetic public
// bundle or encrypted envelopes may be passed here. Never publish the workspace.
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const {pathToFileURL} = require('node:url');
const {setTimeout: sleep} = require('node:timers/promises');
const {isDeepStrictEqual} = require('node:util');

const [role, round] = process.argv.slice(2);
const roles = ['wina', 'winb', 'android'];
const {GITHUB_RUN_ATTEMPT: attempt, NODE_PATH: modules} = process.env;
const filename = 'qa-out.json';
const maxBytes = 4 * 1024 * 1024;
const name = peer => `stellar-qa-a${attempt}-r${round}-${peer}`;
let stage = 'configuration';

// Keep SDK diagnostics (including download URLs) out of the workflow log.
// The bridge receives only fixed failure labels and a process exit status.
function discard(data, encoding, callback) {
  const done = typeof encoding === 'function' ? encoding : callback;
  if (typeof done === 'function') process.nextTick(done);
  return true;
}
process.stdout.write = process.stderr.write = discard;
function fail() {
  fs.writeSync(2, `Stellar QA exchange failed at ${stage}.\n`);
  process.exit(1);
}
process.on('uncaughtException', fail);
process.on('unhandledRejection', fail);

function readPayload(file) {
  const stat = fs.lstatSync(file);
  if (!stat.isFile() || stat.size < 1 || stat.size > maxBytes) throw Error();
  return JSON.parse(fs.readFileSync(file, 'utf8'));
}

async function retry(task) {
  for (let n = 0; ; n++) {
    try {
      return await task();
    } catch {
      if (n >= 3) throw Error();
      await sleep(1000 * 2 ** n);
    }
  }
}

async function exchange() {
  if (!roles.includes(role) || !/^(?:[0-9]|1[0-9]|20)$/.test(round) ||
      !/^[1-9]\d*$/.test(attempt) || !modules || !process.env.ACTIONS_RUNTIME_TOKEN) throw Error();
  // Bound SDK-internal retries as well as our polling loop.
  setTimeout(fail, round === '0' ? 640000 : 100000);
  // The ESM loader ignores NODE_PATH. Resolve the pinned toolkit explicitly
  // so this works from the same CommonJS launcher on both Windows and Linux.
  const entry = path.resolve(modules.split(path.delimiter)[0], '@actions/artifact/lib/artifact.js');
  const {DefaultArtifactClient} = await import(pathToFileURL(entry).href);
  const client = new DefaultArtifactClient();
  const list = async () => (await client.listArtifacts()).artifacts;
  const own = readPayload(filename);
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'stellar-exchange-'));
  const outgoing = path.join(dir, filename);
  const incoming = path.resolve(`qa-in.${process.pid}.tmp`);

  async function receive(item) {
    const dest = fs.mkdtempSync(path.join(dir, 'recv-'));
    try {
      const download = await client.downloadArtifact(item.id, {
        path: dest, expectedHash: item.digest
      });
      if (download.digestMismatch || fs.readdirSync(dest).length !== 1) throw Error();
      return readPayload(path.join(dest, filename));
    } finally {
      fs.rmSync(dest, {recursive: true, force: true});
    }
  }

  try {
    stage = 'upload';
    fs.writeFileSync(outgoing, JSON.stringify(own), {flag: 'wx'});
    let sent = false;
    await retry(async () => {
      // Finalization may succeed even when its response is interrupted.
      // Artifacts are immutable, so check the bytes before accepting a retry.
      if (sent) {
        const previous = (await list()).find(a => a.name === name(role));
        if (previous) {
          if (!isDeepStrictEqual(await receive(previous), own)) throw Error();
          return;
        }
      }
      sent = true;
      const result = await client.uploadArtifact(name(role), [outgoing], dir,
        {retentionDays: 1, compressionLevel: 0});
      if (!result.id) throw Error();
    });

    stage = 'waiting for peers';
    const others = roles.filter(peer => peer !== role);
    let matches;
    for (let poll = 0; ; poll++) {
      const current = await retry(list);
      matches = others.map(peer => current.find(a => a.name === name(peer)));
      if (matches.every(Boolean)) break;
      await sleep(poll < 12 ? 1500 : 4000);
    }
    stage = 'download';
    const payloads = await Promise.all(matches.map(item => retry(() => receive(item))));
    const result = Object.fromEntries(roles.map(peer =>
      [peer, peer === role ? own : payloads[others.indexOf(peer)]]));
    stage = 'commit';
    fs.writeFileSync(incoming, JSON.stringify(result), {flag: 'wx'});
    fs.renameSync(incoming, path.resolve('qa-in.json'));
  } finally {
    fs.rmSync(incoming, {force: true});
    fs.rmSync(dir, {recursive: true, force: true});
  }
}

exchange().then(() => process.exit(0), fail);
