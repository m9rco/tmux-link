// A remote program prints URLs as plain xterm cells, not HTML anchors. Detect
// them in the displayed buffer (including soft-wrapped rows) so a tap can open
// the link without sending anything to the PTY. Only http/https leave the app.

// Exclude whitespace, quotes, angle brackets and CJK punctuation that commonly
// wraps a URL in terminal output. Parentheses are legal (Wikipedia links).
const terminalURLPattern = /https?:\/\/[^\s<>"'`\\^{}|，。；：！？、（）【】「」《》]+/gi;
const terminalURLClosers = {
  ')': '(', ']': '[', '}': '{', '»': '«',
  '）': '（', '】': '【', '」': '「', '》': '《'
};

function sanitizeTerminalURL(raw) {
  if (typeof raw !== 'string' || !raw.length || raw.length > 2048) return null;
  const text = raw.trim();
  if (!/^https?:\/\//i.test(text)) return null;
  try {
    const parsed = new URL(text);
    if ((parsed.protocol !== 'http:' && parsed.protocol !== 'https:') || !parsed.hostname) return null;
  } catch { return null; }
  return text;
}

function trimTerminalURL(raw) {
  let text = raw.replace(/[.,;:!?…]+$/, '');
  for (;;) {
    const last = text.at(-1);
    const opener = terminalURLClosers[last];
    if (!opener) break;
    const opens = text.split(opener).length - 1;
    const closes = text.split(last).length - 1;
    if (closes <= opens) break;  // Balanced: the bracket belongs to the URL.
    text = text.slice(0, -1);
  }
  return text.replace(/[.,;:!?…]+$/, '');
}

function findTerminalURLs(text) {
  const matches = [];
  terminalURLPattern.lastIndex = 0;
  for (let match; (match = terminalURLPattern.exec(text));) {
    const url = sanitizeTerminalURL(trimTerminalURL(match[0]));
    if (url) matches.push({url, from: match.index, to: match.index + url.length});
  }
  return matches;
}

// Reassemble the logical line around `row`. A phone's narrow grid splits almost
// every long URL across soft-wrapped rows, so cell-to-character offsets must
// span all of them for both hit testing and xterm's link ranges.
function terminalLinkLine(term, row) {
  const buffer = term.buffer.active;
  const first = Math.max(0, Math.min(row, buffer.length - 1));
  const start = (() => {
    let y = first;
    while (y > 0 && buffer.getLine(y)?.isWrapped) y--;
    return y;
  })();
  let end = start;
  while (end + 1 < buffer.length && buffer.getLine(end + 1)?.isWrapped) end++;
  const cells = [];
  let text = '';
  for (let y = start; y <= end; y++) {
    const line = buffer.getLine(y);
    if (!line) break;
    for (let x = 0; x < term.cols;) {
      const cell = line.getCell(x);
      if (!cell) break;
      const width = Math.max(1, cell.getWidth());
      const chars = cell.getChars() || ' '.repeat(width);
      cells.push({from: text.length, to: text.length + chars.length, row: y, col: x});
      text += chars;
      x += width;
    }
  }
  return {text, cells};
}

// xterm link ranges use 1-based absolute rows and 1-based inclusive columns.
function terminalLinksInLine(term, row) {
  const {text, cells} = terminalLinkLine(term, row);
  if (!cells.length) return [];
  const links = [];
  for (const match of findTerminalURLs(text)) {
    const start = cells.find(cell => cell.from <= match.from && cell.to > match.from);
    let end = null;
    for (const cell of cells) {
      if (cell.from < match.to && cell.to >= match.to) end = cell;
    }
    if (!start || !end) continue;
    links.push({text: match.url, range: {
      start: {x: start.col + 1, y: start.row + 1},
      end: {x: end.col + 1, y: end.row + 1}
    }});
  }
  return links;
}

function terminalLinkContains(link, position, cols) {
  const start = link.range.start.y * cols + link.range.start.x;
  const end = link.range.end.y * cols + link.range.end.x;
  return start <= position && position <= end;
}

let terminalLinkProvider = null;

// TUI composers (ratatui, bubbletea, ...) lay out long text row by row instead
// of letting the terminal wrap it, so a single URL becomes several independent
// buffer lines. Read cells together with their column spans to stitch such a
// chain back together, including wide characters.
function terminalRowCells(term, y) {
  const line = term.buffer.active.getLine(y);
  if (!line) return null;
  let text = '';
  const colOf = [], ends = [];
  for (let x = 0; x < term.cols;) {
    const cell = line.getCell(x);
    if (!cell) break;
    const width = Math.max(1, cell.getWidth());
    const chars = cell.getChars() || ' '.repeat(width);
    for (let i = 0; i < chars.length; i++) { colOf.push(x); ends.push(x + width - 1); }
    text += chars;
    x += width;
  }
  return {text, colOf, ends};
}

const terminalURLSegment = /^[^\s<>"'`\\^{}|，。；：！？、（）【】「」《》]+$/;
const terminalURLStart = /https?:\/\//i;

function terminalURLSegmentText(text) {
  const body = text.replace(/\s+$/, '');
  return body.length && !/^\s/.test(body) && terminalURLSegment.test(body) ? body : null;
}

function terminalURLChain(term, row) {
  const buffer = term.buffer.active;
  let start = -1, from = 0;
  for (let y = row; y >= 0 && row - y <= 64; y--) {
    const data = terminalRowCells(term, y);
    if (!data) break;
    const body = data.text.replace(/\s+$/, '');
    const match = terminalURLStart.exec(body);
    if (match && terminalURLSegment.test(body.slice(match.index))) {
      start = y; from = match.index; break;
    }
    // Only a row made entirely of URL characters can precede the first row.
    if (!terminalURLSegmentText(body)) break;
  }
  if (start < 0) return null;
  const first = terminalRowCells(term, start);
  const firstBody = first.text.replace(/\s+$/, '');
  let text = firstBody.slice(from);
  const segments = [{row: start, fromCol: first.colOf[from],
                     toCol: first.ends[Math.max(from, firstBody.length - 1)]}];
  for (let y = start + 1; y < buffer.length && y - start <= 64; y++) {
    const data = terminalRowCells(term, y);
    if (!data) break;
    const body = terminalURLSegmentText(data.text);
    // A row starting a new URL ends this chain; prose and blank lines already
    // fail the segment test because they contain spaces.
    if (!body || terminalURLStart.test(body.slice(0, 8))) break;
    text += body;
    segments.push({row: y, fromCol: data.colOf[0], toCol: data.ends[body.length - 1]});
  }
  const url = sanitizeTerminalURL(trimTerminalURL(text));
  if (!url) return null;
  const last = segments[segments.length - 1];
  return {text: url, segments,
    range: {start: {x: segments[0].fromCol + 1, y: start + 1},
            end: {x: last.toCol + 1, y: last.row + 1}}};
}

function terminalChainContains(chain, row, col) {
  return chain.segments.some(s => s.row === row && col >= s.fromCol && col <= s.toCol);
}

// OSC 8 hyperlinks keep the URI on the cell attributes rather than in the
// visible text. xterm's own provider can resolve it; this is a read-only
// lookup that simply degrades to "no link" if the internals ever change.
function terminalOSCLinkAt(term, row, position) {
  const service = term._core?._linkProviderService;
  const providers = service?.linkProviders?.values ? [...service.linkProviders.values()] : [];
  for (const provider of providers) {
    if (provider === terminalLinkProvider) continue;
    let hit;
    try {
      provider.provideLinks(row + 1, links => {
        hit = links?.find(link => terminalLinkContains(link, position, term.cols) &&
          sanitizeTerminalURL(link.text));
      });
    } catch { hit = undefined; }
    if (hit) return sanitizeTerminalURL(hit.text);
  }
  return null;
}

function terminalLinkAt(term, point) {
  const buffer = term.buffer.active;
  const absoluteRow = buffer.viewportY + point.row;
  const position = (absoluteRow + 1) * term.cols + (point.col + 1);
  // An explicit OSC 8 URI is authoritative: its label may be a short word or
  // just one fragment of a much longer address.
  const explicit = terminalOSCLinkAt(term, absoluteRow, position);
  if (explicit) return explicit;
  const chain = terminalURLChain(term, absoluteRow);
  if (chain && terminalChainContains(chain, absoluteRow, point.col)) return chain.text;
  const plain = terminalLinksInLine(term, absoluteRow)
    .find(link => terminalLinkContains(link, position, term.cols));
  return plain?.text ?? null;
}

function openTerminalLink(url) {
  const clean = sanitizeTerminalURL(url);
  if (clean) bridge.postMessage({openURL: clean});
}

function registerTerminalLinks(term) {
  terminalLinkProvider = {
    provideLinks(y, callback) {
      // A split URL is offered once, on its starting row, with a range covering
      // every row so the hover underline follows the whole address.
      const chain = terminalURLChain(term, y - 1);
      if (chain && chain.range.start.y === y) {
        callback([{text: chain.text, range: chain.range,
          activate: () => openTerminalLink(chain.text),
          hover: () => {}, leave: () => {}}]);
        return;
      }
      callback(terminalLinksInLine(term, y - 1)
        .filter(link => link.range.start.y === y)
        .map(link => ({
          text: link.text,
          range: link.range,
          activate: () => openTerminalLink(link.text),
          hover: () => {},
          leave: () => {}
        })));
    }
  };
  term.registerLinkProvider(terminalLinkProvider);
}
