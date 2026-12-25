// Run the inline page scripts with an empty dashboard and no network access.
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { runInNewContext } = require('node:vm');

function element(tagName) {
  return {
    tagName, children: [], dataset: {}, classList: { add() {}, toggle() {} },
    append(...items) { this.children.push(...items); },
    replaceChildren(...items) { this.children = items; },
    prepend(...items) { this.children.unshift(...items); },
    querySelectorAll: () => [], setAttribute() {}, remove() {}, close() {},
    addEventListener(type, handler) { this['on' + type] = handler; },
  };
}

function render(file, dataset) {
  const html = readFileSync(__dirname + '/' + file, 'utf8');
  // Results from one home say nothing about the reader's.
  assert.doesNotMatch(html, /\btested\b|\btest (?:history|results?)\b|played video on a TV|opened on an iPhone/i);
  assert.doesNotMatch(html, /[Nn]ot (yet )?tested on a TV|Still to do: play a film on a TV/);
  assert.doesNotMatch(html, /Working|Connected\.|your iPhones/);
  const nodes = {};
  const get = id => nodes[id] ??= element('div');
  const document = {
    body: { dataset }, documentElement: element('html'), hidden: true,
    getElementById: get, createElement: element, createElementNS: (_, tag) => element(tag),
    querySelector: element, querySelectorAll: () => [], addEventListener() {},
  };
  const window = {
    document, location: { hash: '#add' }, history: {}, URLSearchParams,
    matchMedia: () => element(), getComputedStyle: () => ({ getPropertyValue: () => '' }),
    ResizeObserver: class { observe() {} },
    scrollTo() {}, setInterval() {}, clearTimeout() {}, addEventListener() {},
  };
  runInNewContext(html.split('<script>')[1].split('</script>')[0], { ...window, window }, { filename: file });
  return nodes;
}

for (const board of ['true', 'false']) {
  for (const issues of ['', 'https://github.com/example/lab/issues/new']) {
    const page = render('../src/page.html', { board, issues });
    assert.equal(page.ideas.hidden, false);
    assert.equal(page.ideas.children.length, 6);
    for (const idea of page.ideas.children) {
      assert.equal(idea.children.some(child => child.tagName === 'a'), Boolean(issues));
    }
    const note = page.explain.textContent;
    assert.match(note, /Nothing is installed/);
    if (issues) assert.match(note, /Choose an idea/);
    else assert.match(note, /set repo in dashboard\.json/);

    assert.equal(page.features, undefined);
  }
}

const docs = render('../../docs/index.html', {});
assert.doesNotMatch(readFileSync(__dirname + '/../../README.md', 'utf8'), /Playing on a TV is not tested/);
assert.equal(docs.state, undefined);
assert.match(docs.links.innerHTML.split('</tr>')[0], /Plex to a TV/);
assert.doesNotMatch(docs.links.innerHTML, /Working|Linked to your|is connected/);
assert.doesNotMatch(docs.say.innerHTML, /Connected to NordVPN/);
assert.match(docs.links.innerHTML, /Books/);
assert.match(docs.dirs.innerHTML, /books\//);
assert.match(docs.dirs.innerHTML, /setup\.ps1/);
const ports = docs.ports.innerHTML.split('</tr>');
assert.match(ports.find(row => row.includes('Books')), /\b8083\b.*This PC and Tailscale/);
assert.match(ports.find(row => row.includes('Dashboard')), /\b8787\b.*This PC/);
docs.pick.onclick({ target: { closest: () => ({ dataset: { k: 'away' } }) } });
assert.match(docs.say.innerHTML, /Books/);
console.log('Dashboard page checks passed.');
