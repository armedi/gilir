// @vitest-environment jsdom
import { describe, expect, test } from 'vitest';
import { marked } from 'marked';
import { taskCheckboxOffsets, toggleTaskCheckbox } from '../markdown-tasks';

function markers(source) {
  return taskCheckboxOffsets(source).map((offset) => source.slice(offset, offset + 1));
}

function taskCount(source) {
  let count = 0;
  const walk = (tokens) => {
    for (const token of tokens) {
      if (token?.task) count += 1;
      if (token?.items) walk(token.items);
      if (token?.tokens) walk(token.tokens);
    }
  };
  walk(marked.lexer(source, { gfm: true, breaks: true }));
  return count;
}

describe('taskCheckboxOffsets', () => {
  test('finds every marker in a basic list', () => {
    const source = '- [ ] todo\n- [x] done';
    expect(markers(source)).toEqual([' ', 'x']);
  });

  test('ignores markers in fenced code blocks', () => {
    const source = '```md\n- [ ] code\n- [x] code\n```\n\n- [ ] real';
    expect(markers(source)).toEqual([' ']);
  });

  test('fenced code inside a list item never shifts the mapping', () => {
    const source = '- intro\n  ```\n  - [ ] code\n  ```\n- [ ] real';
    expect(markers(source)).toEqual([' ']);
    expect(toggleTaskCheckbox(source, 0)).toBe('- intro\n  ```\n  - [ ] code\n  ```\n- [x] real');
  });

  test('indented code inside a list item never shifts the mapping', () => {
    const source = '- intro\n\n      - [ ] code\n\n- [ ] real';
    expect(markers(source)).toEqual([' ']);
  });

  test('a same-line nested task list maps both markers', () => {
    const source = '- - [ ] nested\n- [ ] next';
    expect(markers(source)).toEqual([' ', ' ']);
    expect(toggleTaskCheckbox(source, 0)).toBe('- - [x] nested\n- [ ] next');
  });

  test('a lazily continued blockquote keeps later task items aligned', () => {
    const source = '> before\nlazy\n> - [ ] item\n\n- [ ] next';
    expect(markers(source)).toEqual([' ', ' ']);
    expect(toggleTaskCheckbox(source, 1)).toBe('> before\nlazy\n> - [ ] item\n\n- [x] next');
  });

  test('ignores markers in tilde fences', () => {
    const source = '~~~\n- [ ] code\n~~~\n- [x] real';
    expect(markers(source)).toEqual(['x']);
  });

  test('ignores markers in indented and tab-indented code blocks', () => {
    expect(markers('    - [ ] code\n\n- [ ] real')).toEqual([' ']);
    expect(markers('\t- [ ] code\n\n- [x] real')).toEqual(['x']);
  });

  test('handles nested lists', () => {
    const source = '- [ ] a\n  - [x] b\n    - [ ] c';
    expect(markers(source)).toEqual([' ', 'x', ' ']);
  });

  test('handles mixed bullet and ordered markers', () => {
    const source = '* [ ] star\n\n+ [x] plus\n\n1. [ ] one\n2. [X] two';
    expect(markers(source)).toEqual([' ', 'x', ' ', 'X']);
  });

  test('handles blockquoted task lists', () => {
    const source = '> - [ ] one\n>   - [x] two\n>     - [ ] three\n\n- [ ] four';
    expect(markers(source)).toEqual([' ', 'x', ' ', ' ']);
  });

  test('ignores markers inside fenced code in a blockquote', () => {
    const source = '> ```\n> - [ ] code\n> ```\n\n- [ ] real';
    expect(markers(source)).toEqual([' ']);
  });

  test('ignores markers inside fenced code nested in a list item', () => {
    const source = '- item\n  ```md\n  - [ ] fake\n  ```\n  - [ ] real';
    expect(markers(source)).toEqual([' ']);
  });

  test('ignores inline code markers', () => {
    const source = '`- [ ] inline`\n\n- [ ] real';
    expect(markers(source)).toEqual([' ']);
  });

  test('handles loose lists and multi-line items', () => {
    expect(markers('- [ ] a\n\n- [x] b\n\n  paragraph')).toEqual([' ', 'x']);
    expect(markers('- [ ] first\n  continues\n\n- [x] second')).toEqual([' ', 'x']);
  });

  test('handles duplicate item text positionally', () => {
    expect(markers('- [ ] same\n- [ ] same\n- [ ] same')).toEqual([' ', ' ', ' ']);
    expect(markers('- [ ] a\n  - [ ] a\n- [ ] b')).toEqual([' ', ' ', ' ']);
  });

  test('handles CRLF sources', () => {
    expect(markers('- [ ] a\r\n- [x] b')).toEqual([' ', 'x']);
  });

  test('counts one marker per task token', () => {
    const source = [
      '### Heading',
      '',
      '1. step',
      '   - [ ] sub',
      '2. [x] second',
      '',
      '| a | b |',
      '|---|---|',
      '| - [ ] not a task | y |',
      '',
      '```',
      '- [ ] fenced',
      '```',
      '',
      '> - [ ] quoted',
    ].join('\n');
    expect(taskCheckboxOffsets(source)).toHaveLength(taskCount(source));
  });

  test('returns nothing for empty or plain sources', () => {
    expect(taskCheckboxOffsets('')).toEqual([]);
    expect(taskCheckboxOffsets('just text\n\n- plain item')).toEqual([]);
  });
});

describe('toggleTaskCheckbox', () => {
  test('checks an unchecked item', () => {
    expect(toggleTaskCheckbox('- [ ] a\n- [x] b', 0)).toBe('- [x] a\n- [x] b');
  });

  test('unchecks a checked item, preserving the letter case', () => {
    expect(toggleTaskCheckbox('- [ ] a\n- [X] b', 1)).toBe('- [ ] a\n- [ ] b');
  });

  test('never mutates fenced code', () => {
    const source = '```md\n- [ ] code\n```\n\n- [ ] real';
    expect(toggleTaskCheckbox(source, 0)).toBe('```md\n- [ ] code\n```\n\n- [x] real');
  });

  test('never mutates indented code', () => {
    const source = '    - [ ] code\n\n- [ ] real';
    expect(toggleTaskCheckbox(source, 0)).toBe('    - [ ] code\n\n- [x] real');
  });

  test('toggles nested items independently', () => {
    const source = '- [ ] a\n  - [x] b\n    - [ ] c';
    expect(toggleTaskCheckbox(source, 2)).toBe('- [ ] a\n  - [x] b\n    - [x] c');
    expect(toggleTaskCheckbox(source, 1)).toBe('- [ ] a\n  - [ ] b\n    - [ ] c');
  });

  test('toggles blockquoted items', () => {
    const source = '> - [ ] q\n>   more\n\n- [ ] real';
    expect(toggleTaskCheckbox(source, 0)).toBe('> - [x] q\n>   more\n\n- [ ] real');
  });

  test('round-trips checked state back to the original source', () => {
    const source = '- [ ] a\n  - [x] b\n> - [x] q\n\n1. [ ] one';
    for (let index = 0; index < taskCheckboxOffsets(source).length; index += 1) {
      expect(toggleTaskCheckbox(toggleTaskCheckbox(source, index), index)).toBe(source);
    }
  });

  test('normalizes an uppercase [X] to [x] when re-checked', () => {
    // The marker letter is not part of the draft we keep, so a toggled item is
    // written back as a lowercase [x].
    expect(toggleTaskCheckbox(toggleTaskCheckbox('- [X] q', 0), 0)).toBe('- [x] q');
  });

  test('returns the source unchanged for out-of-range or invalid indexes', () => {
    const source = '- [ ] a';
    expect(toggleTaskCheckbox(source, 5)).toBe(source);
    expect(toggleTaskCheckbox(source, -1)).toBe(source);
    expect(toggleTaskCheckbox(source, 0.5)).toBe(source);
    expect(toggleTaskCheckbox(source, NaN)).toBe(source);
  });

  test('handles empty input', () => {
    expect(toggleTaskCheckbox('', 0)).toBe('');
    expect(toggleTaskCheckbox(null, 0)).toBe(null);
  });
});
