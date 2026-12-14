// Bro's side of the task-model messages, for BroTaskModelHost.swift: the module that voice/bro-task-models.patch adds to
// the Bro server, run as it is. Its model table and the gateway around it are stood in for, because they are not in this
// repository. Each input line is what the app sent, or {"test":...}; each output line goes to the app, or answers the test.
import { createInterface } from 'node:readline';
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { pathToFileURL } from 'node:url';

const dir = mkdtempSync(join(tmpdir(), 'violet-bro-contract-'));
process.on('exit', () => rmSync(dir, { recursive: true, force: true }));
const file = (name, text) => {
  mkdirSync(dirname(join(dir, name)), { recursive: true });
  writeFileSync(join(dir, name), text);
};
const patch = readFileSync(process.argv[2], 'utf8');
const part = patch.split(/^diff --git /m).find(x => x.startsWith('a/server/violet-task-models.mjs '));
file('violet-task-models.mjs', part.split('\n').filter(l => l.startsWith('+') && !l.startsWith('+++')).map(l => l.slice(1)).join('\n'));
file('model-switch.mjs', `const names={'gpt-6-astra':'GPT-6 Astra','gpt-6-sol':'GPT-6 Sol','gpt-6-luna':'GPT-6 Luna'};
export const modelRoute=(model,effort='medium',serviceTier='default')=>{if(!names[model])throw Error('unknown');return {model,effort,serviceTier};};
export const modelLabel=r=>(names[r.model]||r.model)+' · '+r.effort+' · '+r.serviceTier;`);
file('baseten/gateway.mjs', "export const BASETEN_MODEL='baseten';");
file('cerebras/gateway.mjs', "export const CEREBRAS_MODEL='cerebras';");
file('local-model.mjs', "export const LOCAL_MODEL='local';");
file('dwarfstar-model.mjs', "export const DWARFSTAR_MODEL='dwarfstar';");
file('lfm-model.mjs', 'export const isLfmModel=()=>false;');
const { VioletTaskModels, VioletTaskLane, receiveTaskRoute } = await import(pathToFileURL(join(dir, 'violet-task-models.mjs')));

const send = o => process.stdout.write(JSON.stringify(o) + '\n');
const entry = (slug, efforts) => ({ slug, supported_reasoning_levels: efforts.map(effort => ({ effort })), service_tiers: [{ id: 'priority' }] });
const catalog = [entry('gpt-6-astra', ['low', 'medium', 'high', 'ultra']), entry('gpt-6-sol', ['low', 'medium']), entry('gpt-6-luna', ['low'])];
let account = ['gpt-6-astra', 'gpt-6-sol'], shared = { model: 'gpt-6-luna', effort: 'low', serviceTier: 'default' };
let now = 1e6, running = null, next = 0, state = {};
const started = [];

const models = new VioletTaskModels({
  now: () => now, shared: () => shared, catalog: () => catalog,
  accountModels: async () => { if (!account) throw Error('offline'); return account; },
});
const lane = new VioletTaskLane({
  models, ready: () => true, idle: () => !running, joinable: () => !!running, enqueue: step => { void Promise.resolve().then(step); },
});

// What server.mjs and watch-voice.mjs do around them.
function request(text, typed) {
  const id = (typed ? 'violet-' : 'watch-') + ++next;
  const result = (text, failed) => send({ type: 'watch.result', ...(typed ? { delivery: 'text' } : {}), text, requestId: id, state: failed ? 'failed' : 'completed' });
  send({ type: 'watch.progress', ...(typed ? { delivery: 'text' } : {}), text: 'Working', requestId: id });
  const begin = route => { running = { id, result }; started.push({ text, route }); };
  if (!state.taskRoute) return begin(null);
  let refused;
  void lane.accept({
    id, choice: state.taskRoute, notify: send, refuse: text => { refused = text; },
    start: async item => { begin(item.route); lane.beginTurn(item); return { joined: false }; },
  }).then(() => { if (refused) result(refused, true); });
}

const tests = {
  connect: () => { state = {}; send({ type: 'watch.ready', model: 'Bro', voice: 'v', sampleRate: 24000, taskModels: models.capability() }); },
  list: async m => send({ list: await models.snapshot({ refresh: m.refresh === true }) }),
  started: () => send({ started }),
  speak: m => request(m.text, false),
  other: () => { running = { result: () => {} }; lane.beginTurn(null); },
  finish: () => { const ended = running; running = null; ended?.result('Done.', false); lane.drain(); },
  reroute: m => lane.rerouted(m.from, m.to),
  set: m => { if ('account' in m) account = m.account; if (m.shared) shared = m.shared; now += m.later || 0; lane.deadlineMs = m.deadline ?? lane.deadlineMs; },
};
createInterface({ input: process.stdin }).on('line', line => {
  const m = JSON.parse(line);
  if (m.test) return void tests[m.test](m);
  if (receiveTaskRoute(m, state, send, models)) return;
  if (m.type === 'violet.text') request(m.text, true);
}).on('close', () => process.exit());
