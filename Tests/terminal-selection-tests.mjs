// Exercise selection through the bundled renderer; no hosts, credentials or remote sessions.
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
const { chromium, webkit } = await import(process.env.MOSHROOM_PLAYWRIGHT_MODULE || 'playwright');
const engine = process.env.MOSHROOM_BROWSER_ENGINE || 'webkit';
const resources = fileURLToPath(new URL('../Resources/', import.meta.url));
const browser = await (engine === 'webkit' ? webkit : chromium).launch({headless: true,
  ...(engine === 'chromium' && process.env.MOSHROOM_CHROMIUM_EXECUTABLE
    ? {executablePath: process.env.MOSHROOM_CHROMIUM_EXECUTABLE} : {})});
let assertions = 0;
const equal = (actual, expected, label) => { assert.equal(actual, expected, label); assertions++; };
try {
  const page = await browser.newPage({viewport: {width: 1000, height: 650}});
  const errors = [];
  page.on('pageerror', e => errors.push(e.message));
  await page.route('https://moshroom.test/**', async route => {
    const name = new URL(route.request().url()).pathname.slice(1) || 'term.html';
    await route.fulfill({body: await fs.readFile(resources + name),
      contentType: name.endsWith('.js') ? 'application/javascript' : name.endsWith('.css') ? 'text/css' : 'text/html'});
  });
  await page.addInitScript(() => {
    window.events = [];
    window.webkit = {messageHandlers: {
      interOp: {postMessage(m) { events.push(m); }},
      wkScroller: {postMessage(m) {
        if (m.op === 'scrollTo') setTimeout(() => t.scrollPort_.scroller_.reportScroll(m.x, m.y), 0);
      }},
    }};
  });
  const fixtures = [
    {name: 'partial first and last rows with block rail', rows: ['▎ The right app needs', '▎ no reconfiguration.', '▎', '▎ Keep everyone connected.'], start: 2, end: 15,
      clean: 'The right app needs no reconfiguration. Keep everyone'},
    {name: 'two rows starting inside a word', rows: ['▎ first sentence', '▎ second sentence'], start: 5, end: 8, clean: 'st sentence second'},
    {name: 'selection includes every rail', rows: ['  ▎ one', '  ▎ two', '  ▎ three'], clean: 'one two three'},
    {name: 'partial right border', rows: ['│ one   │', '│ two   │', '│ three │'], start: 2, end: 7, clean: 'one two three'},
    {name: 'CJK and combining marks with fixed column borders', rows: ['│ 中é   │', '│ 文ab  │'], clean: '中é 文ab'},
    {name: 'blank lines in a frame', rows: ['▎ one', '', '▎', '▎ two'], clean: 'one two'},
    {name: 'box border lines', rows: ['┌──────┐', '│ one  │', '│ two  │', '└──────┘'], clean: 'one two'},
    {name: 'ordinary pipes and inline blocks', rows: ['printf "a | b ▎ c" | sort', 'echo done'], clean: 'printf "a | b ▎ c" | sort echo done'},
    {name: 'shell continuation operators', rows: ['| grep needle', '| sort'], clean: '| grep needle | sort'},
    {name: 'inconsistent border columns are content', rows: ['▎ first', '  ▎ second'], clean: '▎ first ▎ second'},
    {name: 'one bordered row mixed with prose', rows: ['a block follows', '▎ sample'], clean: 'a block follows ▎ sample'},
    {name: 'a single selected rail is literal', rows: ['▎ sample'], end: 1, clean: '▎'},
    {name: 'box art only is literal', rows: ['┌──┐', '└──┘'], clean: '┌──┐ └──┘'},
    {name: 'block rails only are literal', rows: ['▎', '▎'], clean: '▎ ▎'},
    {name: 'rectangle excludes the border', rows: ['▎ one rest', '▎ two rest'], start: 2, end: 5, rect: true, clean: 'one two'},
    {name: 'soft wrapped URL', rows: ['https://example.test/' + 'abcdefghij'.repeat(10)], clean: 'https://example.test/' + 'abcdefghij'.repeat(10)},
  ];
  for (const f of fixtures) {
    await page.goto('https://moshroom.test/term.html');
    await page.evaluate(() => {
      window.applyUserSettings = () => { term_set('font-family', 'Menlo'); term_set('font-size', 20); };
      term_init(false, true);
    });
    await page.waitForFunction(() => events.some(e => e.op === 'terminalReady'));
    await page.evaluate(rows => { t.realizeSize_(80, 24); term_write(rows.join('\r\n')); }, f.rows);
    await page.waitForTimeout(80);
    const actual = await page.evaluate(f => {
      const g = _mshGeom();
      const lastRow = t.scrollbackRows_.length + t.screen_.cursorPosition.row;
      const end = f.end ?? t.screen_.cursorPosition.column;
      const pt = (row, col) => [g.left + col * g.cw, g.originTop + (row + 0.5) * g.ch];
      term_selBegin(...pt(0, f.start || 0), {rect: !!f.rect});
      term_selExtendTo(...pt(lastRow, end));
      return {clean: term_selText({oneLine: true}), raw: term_selText({raw: true}), state: term_selGeometry().state};
    }, f);
    equal(actual.state, 'active', f.name + ': real selection');
    equal(actual.clean, f.clean, f.name + ': clean copy');
    const expectedRaw = f.rect ? f.rows.map(r => r.slice(f.start, f.end)).join('\n') :
      f.rows.map((r, i) => r.slice(i === 0 ? f.start || 0 : 0, i === f.rows.length - 1 ? f.end : undefined)).join('\n');
    equal(actual.raw, expectedRaw, f.name + ': raw copy preserves selected text');
    // A TUI repaint must not change what the user already selected for copying.
    await page.evaluate(() => term_write('\x1b[H\x1b[2Jreplacement screen'));
    await page.waitForTimeout(80);
    equal(await page.evaluate(() => term_selText({oneLine: true})), f.clean, f.name + ': copied snapshot survives repaint');
  }
  // Selecting more than one screen: the text scrolls while an end is being dragged.
  const fresh = async () => {
    await page.goto('https://moshroom.test/term.html');
    await page.evaluate(() => {
      window.applyUserSettings = () => { term_set('font-family', 'Menlo'); term_set('font-size', 20); };
      term_init(false, true);
    });
    await page.waitForFunction(() => events.some(e => e.op === 'terminalReady'));
    await page.evaluate(() => {
      t.realizeSize_(80, 24);
      window.pt = (row, col) => { const g = _mshGeom(); return [g.left + col * g.cw, g.view.top + (row + 0.5) * g.ch]; };
      // A full-screen program: one header row, 18 rows of transcript starting at `top`, a footer.
      window.paint = top => {
        let out = '\x1b[H\x1b[2KHEADER';
        for (let i = 0; i < 18; i++) out += `\r\n\x1b[2Kcode line ${top + i} = value_${(top + i) * 7}`;
        term_write(out + '\r\n\x1b[2K-----\r\n\x1b[2K> input box\r\n\x1b[2Kfooter');
      };
    });
  };
  const settle = () => page.waitForTimeout(80);
  const lines = (from, to) => Array.from({length: to - from + 1}, (_, i) => `code line ${from + i} = value_${(from + i) * 7}`);

  // The local scrollback, scrolled under a held drag.
  await fresh();
  await page.evaluate(() => term_write(Array.from({length: 120}, (_, i) => 'shell line ' + i).join('\r\n')));
  await settle();
  await page.evaluate(() => t.scrollPort_.scrollRowToTop(10));
  await settle();
  await page.evaluate(() => { term_selBegin(...pt(0, 0)); term_selExtendTo(...pt(5, 13)); });
  await page.evaluate(() => t.scrollPort_.scrollRowToTop(50));
  await settle();
  equal(await page.evaluate(() => term_selText({raw: true})),
    Array.from({length: 46}, (_, i) => 'shell line ' + (10 + i)).join('\n'),
    'local scroll during a drag: the selection grows to the pointer');
  await page.evaluate(() => term_selEndDrag());
  await page.evaluate(() => t.scrollPort_.scrollRowToTop(70));
  await settle();
  equal((await page.evaluate(() => term_selText({raw: true}))).split('\n').length, 46,
    'local scroll after the drag ended: the selection stays on its text');

  // A program that scrolls by repainting, scrolled under a held drag that rests on its footer.
  await fresh();
  await page.evaluate(() => { term_write('\x1b[?1049h'); paint(100); });
  await settle();
  await page.evaluate(() => { term_selBegin(...pt(3, 5)); term_selExtendTo(...pt(22, 4)); });
  for (const top of [103, 106, 109, 115, 121, 130]) {
    await page.evaluate(top => paint(top), top);
    await settle();
  }
  equal(await page.evaluate(() => term_selGeometry().state), 'active', 'repaint scroll during a drag: still a selection');
  await page.evaluate(() => { term_selExtendTo(...pt(10, 12)); term_selEndDrag(); });
  const tall = ['line 102 = value_714', ...lines(103, 138), 'code line 13'].join('\n');
  equal(await page.evaluate(() => term_selText({raw: true})), tall, 'repaint scroll during a drag: every row that passed is copied once');
  equal(await page.evaluate(() => term_selGeometry().start.visible), false, 'the start that left the view has no handle');
  equal(await page.evaluate(() => term_selGeometry().rows), 38, 'rows count the ones out of view');
  // Scrolling on with no drag keeps the text; scrolling back brings the rows into the highlight again.
  await page.evaluate(() => paint(133));
  await settle();
  equal(await page.evaluate(() => term_selText({raw: true})), tall, 'scrolling on after the drag keeps the text');
  for (const top of [125, 117, 110, 104, 100]) {
    await page.evaluate(top => paint(top), top);
    await settle();
  }
  equal(await page.evaluate(() => { const g = term_selGeometry(); return g.state + ' ' + g.start.visible + ' ' + g.end.visible; }),
    'active true false', 'scrolled back to the start: the start is in view again, the end is the one kept aside');
  equal(await page.evaluate(() => term_selText({raw: true})), tall, 'and the text is the same block');
  // A jump that leaves nothing of it on screen: the highlight goes, the text stays.
  await page.evaluate(() => paint(400));
  await settle();
  equal(await page.evaluate(() => term_selGeometry().state), 'clip', 'nothing of it left on screen: a clip');
  equal(await page.evaluate(() => term_selText({raw: true})), tall, 'the clip holds the whole block');

  // Scrolling back before the end leaves: the rows kept aside rejoin the highlight.
  await fresh();
  await page.evaluate(() => { term_write('\x1b[?1049h'); paint(100); });
  await settle();
  await page.evaluate(() => { term_selBegin(...pt(2, 0)); term_selExtendTo(...pt(6, 8)); term_selEndDrag(); });
  const small = [...lines(101, 104), 'code lin'].join('\n');
  for (const top of [102, 104]) {
    await page.evaluate(top => paint(top), top);
    await settle();
  }
  equal(await page.evaluate(() => term_selText({raw: true})), small, 'wheel scroll with no drag: rows leaving the view are kept');
  equal(await page.evaluate(() => term_selGeometry().start.visible), false, 'and the start handle goes');
  for (const top of [102, 100]) {
    await page.evaluate(top => paint(top), top);
    await settle();
  }
  equal(await page.evaluate(() => term_selText({raw: true})), small, 'scrolling back: same text');
  equal(await page.evaluate(() => { const g = term_selGeometry(); return g.state + ' ' + g.start.visible + ' ' + g.rows; }),
    'active true 5', 'scrolling back: the whole selection is on screen again');

  // Held against an edge with nothing local to scroll: the program is asked to scroll, one report at a time.
  await fresh();
  await page.evaluate(() => { term_write('\x1b[?1049h\x1b[?1000h\x1b[?1006h'); paint(100); });
  await settle();
  const wheels = () => page.evaluate(() => events.filter(e => e.op === 'sendString' && /\x1b\[<6[45];/.test(e.data.string)).map(e => e.data.string[4]).join(''));
  await page.evaluate(() => { term_selBegin(...pt(3, 0)); term_selExtendTo(...pt(23, 4)); term_selAutoScroll(2, ...pt(23, 4), 'focus'); term_selAutoScroll(2, ...pt(23, 4), 'focus'); });
  equal(await wheels(), '5', 'edge auto-scroll asks the program for one wheel step down and waits');
  await page.evaluate(() => paint(101));
  await settle();
  await page.evaluate(() => term_selAutoScroll(-1, ...pt(0, 4), 'focus'));
  equal(await wheels(), '54', 'the next step goes out once the repaint landed');
  equal(await page.evaluate(() => term_selText({raw: true}).split('\n')[0]), 'code line 102 = value_714', 'the step up re-selects from the pointer');

  equal(errors.join('; '), '', 'renderer exceptions');
  console.log(`Terminal selection (${engine}): ${assertions} assertions passed`);
} finally { await browser.close(); }
