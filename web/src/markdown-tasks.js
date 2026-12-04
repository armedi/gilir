import { marked } from 'marked';

// GFM task-list checkboxes render as DOM inputs in the order they appear in the
// document. To toggle the right source checkbox we must map that DOM order back
// to offsets in the raw Markdown using marked's token tree, not regexes over the
// source: `- [ ]` inside a fenced or indented code block is not a task item and
// must never be rewritten.
//
// The mapper tracks a per-character offset map through every transformation that
// changes the source view (CRLF normalisation, list-item dedent, blockquote
// prefix stripping), so each returned offset points at the real character in the
// caller's original string.

const TASK_MARKER = /^([ \t]*)([-*+]|\d{1,9}[.)])([ \t]+)\[([ xX])\]/;
const LIST_MARKER = /^([ \t]*)([-*+]|\d{1,9}[.)])([ \t]+)/;

// Drop carriage returns so offsets can be tracked against the LF view marked
// tokenises. The map still points back into the original input, which keeps CRLF
// sources byte-for-byte intact when a single character is flipped.
function normalize(source) {
  let text = '';
  const map = [];
  for (let index = 0; index < source.length; index += 1) {
    if (source[index] === '\r' && source[index + 1] === '\n') continue;
    text += source[index];
    map.push(index);
  }
  return { text, map };
}

function lineRanges(text) {
  const ranges = [];
  let start = 0;
  for (let index = 0; index <= text.length; index += 1) {
    if (index === text.length || text[index] === '\n') {
      ranges.push({ start, end: index, text: text.slice(start, index) });
      start = index + 1;
    }
  }
  return ranges;
}

function join(lines, map, dropFor) {
  let text = '';
  const outMap = [];
  for (let index = 0; index < lines.length; index += 1) {
    const line = lines[index];
    const drop = dropFor(index, line);
    for (let column = drop; column < line.text.length; column += 1) {
      text += line.text[column];
      outMap.push(map[line.start + column]);
    }
    if (index < lines.length - 1) {
      text += '\n';
      outMap.push(map[Math.min(line.end, map.length - 1)]);
    }
  }
  return { text, map: outMap };
}

// Marked strips a list item's continuation indentation before tokenising the
// children. Mirror that so a nested token's `raw` can be found in the item view,
// while the first line keeps the marker the TASK_MARKER regex needs.
function dedent(raw, map, contentIndent) {
  const lines = lineRanges(raw);
  return join(lines, map, (index) => {
    if (index === 0) return 0;
    let drop = 0;
    while (
      drop < contentIndent &&
      (lines[index].text[drop] === ' ' || lines[index].text[drop] === '\t')
    ) {
      drop += 1;
    }
    return drop;
  });
}

// Remove one `>` marker (plus an optional space) per blockquote line. Lazy
// continuation lines have no marker and stay untouched, which matches marked.
function stripQuote(raw, map) {
  const lines = lineRanges(raw);
  return join(lines, map, (index, line) => {
    let column = 0;
    while (column < 3 && (line.text[column] === ' ' || line.text[column] === '\t')) column += 1;
    if (line.text[column] !== '>') return 0;
    let drop = column + 1;
    if (line.text[drop] === ' ') drop += 1;
    return drop;
  });
}

// Walk the block token tree in document order and collect the source offset of
// every task marker bracket. Returns null when any container or task item cannot
// be aligned exactly; a partial list would shift every later index, so callers
// must fail closed instead. Inline tokens own no line and are skipped, but the
// walk never recurses into a token that cannot contain a list.
function collect(tokens, view, map, positions) {
  let cursor = 0;
  for (const token of tokens) {
    if (!token || typeof token.raw !== 'string' || token.raw === '') continue;
    if (token.type !== 'list' && token.type !== 'blockquote') {
      // Only containers with block children matter; advance past anything else
      // so a nested container's raw can still be located after it.
      const index = view.indexOf(token.raw, cursor);
      if (index >= 0) cursor = index + token.raw.length;
      continue;
    }

    const start = view.indexOf(token.raw, cursor);
    if (start < 0) return null;
    const tokenMap = map.slice(start, start + token.raw.length);
    cursor = start + token.raw.length;

    if (token.type === 'blockquote') {
      const inner = stripQuote(token.raw, tokenMap);
      if (collect(token.tokens || [], inner.text, inner.map, positions) === null) return null;
      continue;
    }

    let itemCursor = 0;
    for (const item of token.items || []) {
      const itemStart = token.raw.indexOf(item.raw, itemCursor);
      if (itemStart < 0) return null;
      itemCursor = itemStart + item.raw.length;
      const itemMap = tokenMap.slice(itemStart, itemStart + item.raw.length);
      if (item.task) {
        const match = TASK_MARKER.exec(item.raw);
        if (!match) return null;
        positions.push(itemMap[match[0].length - 2]);
      }
      const marker = LIST_MARKER.exec(item.raw);
      const child = dedent(item.raw, itemMap, marker ? marker[0].length : 0);
      if (collect(item.tokens || [], child.text, child.map, positions) === null) return null;
    }
  }
  return positions;
}

// Alignment against the same token tree the renderer will use, so render order
// and marker order cannot diverge.
export function taskCheckboxOffsetsFromTokens(source, tokens) {
  if (typeof source !== 'string' || !source) return [];
  // Re-lex a normalized copy only if the source has CRLF; marked tokenises the
  // same text, and returned offsets still index the original string.
  const normalized = normalize(source);
  return collect(tokens || [], normalized.text, normalized.map, []);
}

export function taskCheckboxOffsets(source) {
  if (typeof source !== 'string' || !source) return [];
  const normalized = normalize(source);
  const tokens = marked.lexer(normalized.text, { async: false, breaks: true, gfm: true });
  const offsets = taskCheckboxOffsetsFromTokens(source, tokens);
  return offsets || [];
}

// Flip the Nth task checkbox in `source`. Returns the input unchanged when the
// index is out of range, the alignment failed, or the target is not a marker, so
// a stale DOM click cannot corrupt the draft.
export function toggleTaskCheckbox(source, index) {
  if (typeof source !== 'string') return source;
  const offsets = taskCheckboxOffsets(source);
  if (!Number.isInteger(index) || index < 0 || index >= offsets.length) return source;
  const offset = offsets[index];
  const current = source[offset];
  if (current !== ' ' && current !== 'x' && current !== 'X') return source;
  const next = current === ' ' ? 'x' : ' ';
  return source.slice(0, offset) + next + source.slice(offset + 1);
}
