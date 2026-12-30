// Exercise the production retry handler without a browser or running analysis.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const {test} = require('node:test');
const source = fs.readFileSync(path.join(__dirname, '../assets/wings-run.js'), 'utf8');
const start = source.indexOf('  async function resumeRun(');
const end = source.indexOf('  async function stopRun(', start);
assert.ok(start >= 0 && end > start);

function fixture() {
  const elements = {resumeRun: {}, resumeSerialRun: {}, statusSubtitle: {}};
  const requests = [], opened = [];
  const sandbox = {
    state: {runId: 'saved-run', statusRequest: 0}, localOrigin: '',
    $: id => elements[id], clearInterval() {},
    openRun: id => opened.push(id), refreshRuns() {},
    fetch: async (url, options) => {requests.push({url, options}); return {ok: true};}
  };
  vm.createContext(sandbox);
  vm.runInContext(source.slice(start, end), sandbox);
  return {sandbox, elements, requests, opened};
}

test('ordinary and serial retries call distinct POST endpoints', async () => {
  for (const serial of [false, true]) {
    const f = fixture();
    await f.sandbox.resumeRun(serial);
    assert.equal(f.requests[0].url, `/api/runs/saved-run/${serial ? 'resume-serial' : 'resume'}`);
    assert.equal(f.requests[0].options.method, 'POST');
    assert.deepEqual(f.opened, ['saved-run']);
    assert.equal(f.elements.resumeSerialRun.disabled, false);
  }
});

test('admission rejection is visible and both retry buttons recover', async () => {
  const f = fixture();
  f.sandbox.fetch = async () => ({ok: false, json: async () => ({error: 'Not enough available memory'})});
  await f.sandbox.resumeRun(true);
  assert.match(f.elements.statusSubtitle.textContent, /Not enough available memory/);
  assert.equal(f.sandbox.state.resumePending, false);
  assert.equal(f.elements.resumeRun.disabled, false);
  assert.equal(f.elements.resumeSerialRun.disabled, false);
  assert.equal(f.opened.length, 0);
});

test('pending request blocks duplicate ordinary and serial resumes', async () => {
  const f = fixture();
  let resolve, count = 0;
  f.sandbox.fetch = () => {count++; return new Promise(done => {resolve = done;});};
  const pending = f.sandbox.resumeRun(true);
  assert.equal(f.elements.resumeRun.disabled, true);
  assert.equal(f.elements.resumeSerialRun.disabled, true);
  await f.sandbox.resumeRun();
  await f.sandbox.resumeRun(true);
  assert.equal(count, 1);
  resolve({ok: true});
  await pending;
});

test('a response for a different selected run does not reopen the previous run', async () => {
  const f = fixture();
  let resolve;
  f.sandbox.fetch = () => new Promise(done => {resolve = done;});
  const pending = f.sandbox.resumeRun(true);
  f.sandbox.state.runId = 'another-run';
  resolve({ok: true});
  await pending;
  assert.equal(f.opened.length, 0);
});
