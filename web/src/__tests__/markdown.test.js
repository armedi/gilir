// @vitest-environment jsdom
import { describe, expect, test } from 'vitest';
import DOMPurify from 'dompurify';
import { copyCodeText, renderMarkdown } from '../markdown';

function parse(html) {
  const host = document.createElement('div');
  host.innerHTML = html;
  return host;
}

describe('renderMarkdown sanitization', () => {
  test('removes dangerous tags', () => {
    const host = parse(
      renderMarkdown(
        '<script>alert(1)</script>\n\n<p>ok</p>\n\n<iframe src="x"></iframe>\n\n<style>p{}</style>\n\n<svg><circle /></svg>',
      ),
    );
    expect(host.querySelector('script')).toBeNull();
    expect(host.querySelector('iframe')).toBeNull();
    expect(host.querySelector('style')).toBeNull();
    expect(host.querySelector('svg')).toBeNull();
    expect(host.textContent).toContain('ok');
  });

  test('drops images and their event handlers', () => {
    const host = parse(renderMarkdown('<img src="x" onerror="alert(1)">'));
    expect(host.querySelector('img')).toBeNull();
    expect(host.innerHTML).not.toMatch(/onerror/i);
  });

  test('strips style and data attributes', () => {
    const host = parse(renderMarkdown('<p style="color:red" data-x="1">text</p>'));
    const paragraph = host.querySelector('p');
    expect(paragraph.getAttribute('style')).toBeNull();
    expect(paragraph.getAttribute('data-x')).toBeNull();
  });

  test('keeps but hardens http links and drops javascript: hrefs', () => {
    const host = parse(renderMarkdown('[ok](https://example.com) [bad](javascript:alert(1))'));
    const [ok, bad] = host.querySelectorAll('a');
    expect(ok.getAttribute('href')).toBe('https://example.com');
    expect(ok.getAttribute('target')).toBe('_blank');
    expect(ok.getAttribute('rel')).toBe('noopener noreferrer');
    expect(bad.getAttribute('href') || '').not.toMatch(/^javascript:/i);
  });

  test('strips every non-checkbox input', () => {
    const host = parse(
      renderMarkdown(
        '<input type="text" value="x">\n\n<input>\n\n<input type="password">\n\n<button>go</button>\n\n<form><input type="checkbox"></form>\n\n<textarea></textarea>',
      ),
    );
    expect(host.querySelectorAll('input')).toHaveLength(0);
    expect(host.querySelector('button')).toBeNull();
    expect(host.querySelector('form')).toBeNull();
    expect(host.querySelector('textarea')).toBeNull();
  });

  test('drops checkbox inputs typed directly into the Markdown', () => {
    const host = parse(renderMarkdown('<input type="checkbox" checked>\n\n<input type=CHECKBOX>'));
    expect(host.querySelectorAll('input')).toHaveLength(0);
  });

  test('drops checkbox inputs that guess the control-attribute shape', () => {
    const host = parse(
      renderMarkdown(
        '<input type="checkbox" name="gilir-task-000000000000000000000000" value="0" checked>',
      ),
    );
    expect(host.querySelectorAll('input')).toHaveLength(0);
  });

  test('counts only GFM checkboxes when raw checkbox inputs are mixed in', () => {
    const source = '- [ ] todo <input type="checkbox" checked>\n- [x] done';
    const host = parse(renderMarkdown(source, { interactiveTasks: true }));
    expect(host.querySelectorAll('input[type="checkbox"]')).toHaveLength(2);
    const indices = Array.from(host.querySelectorAll('input')).map((input) =>
      input.getAttribute('data-task-index'),
    );
    expect(indices).toEqual(['0', '1']);
  });

  test('never leaks attributes onto checked checkbox inputs', () => {
    const host = parse(renderMarkdown('- [x] a'));
    const input = host.querySelector('input');
    expect(input.getAttribute('type')).toBe('checkbox');
    expect(input.hasAttribute('checked')).toBe(true);
    expect(input.hasAttribute('disabled')).toBe(true);
    expect(input.hasAttribute('style')).toBe(false);
    expect(input.hasAttribute('name')).toBe(false);
    expect(input.hasAttribute('value')).toBe(false);
  });
});

describe('renderMarkdown task lists', () => {
  test('renders read-only checkboxes by default', () => {
    const host = parse(renderMarkdown('- [ ] todo\n- [x] done'));
    const inputs = Array.from(host.querySelectorAll('input'));
    expect(inputs).toHaveLength(2);
    expect(inputs.every((input) => input.disabled)).toBe(true);
    expect(inputs.every((input) => input.getAttribute('type') === 'checkbox')).toBe(true);
  });

  test('enables checkboxes only when asked', () => {
    const host = parse(renderMarkdown('- [ ] todo', { interactiveTasks: true }));
    const input = host.querySelector('input');
    expect(input.disabled).toBe(false);
    expect(input.classList.contains('task-checkbox')).toBe(true);
  });

  test('styles task list items and hides their bullet markers', () => {
    const host = parse(renderMarkdown('- [ ] todo\n- [x] done'));
    const list = host.querySelector('ul');
    expect(list.classList.contains('contains-task-list')).toBe(true);
    expect(host.querySelectorAll('li.task-list-item')).toHaveLength(2);
  });

  test('detects task items in loose lists', () => {
    const host = parse(renderMarkdown('- [ ] a\n\n- [x] b\n\n  paragraph'));
    expect(host.querySelectorAll('li.task-list-item')).toHaveLength(2);
  });

  test('indexes checkboxes in document order across nesting and quotes', () => {
    const source = '- [ ] a\n  - [x] b\n\n> 1. [X] quoted\n\n- [ ] c';
    const host = parse(renderMarkdown(source, { interactiveTasks: true }));
    const indices = Array.from(host.querySelectorAll('input')).map((input) =>
      Number(input.getAttribute('data-task-index')),
    );
    expect(indices).toEqual([0, 1, 2, 3]);
  });

  test('ignores task markers inside fenced code', () => {
    const host = parse(
      renderMarkdown('```md\n- [ ] code\n```\n\n- [ ] real', { interactiveTasks: true }),
    );
    expect(host.querySelectorAll('input')).toHaveLength(1);
    expect(host.querySelector('pre').textContent).toContain('- [ ] code');
  });

  test('gives each checkbox an accessible label', () => {
    const host = parse(renderMarkdown('- [ ] write the report\n- [x] ship it'));
    const labels = Array.from(host.querySelectorAll('input')).map((input) =>
      input.getAttribute('aria-label'),
    );
    expect(labels).toEqual(['write the report', 'ship it']);
  });
});

describe('renderMarkdown code blocks', () => {
  test('wraps fenced code with a language label and copy button', () => {
    const host = parse(renderMarkdown('```go\nfmt.Println("hi")\n```'));
    const block = host.querySelector('.md-code-block');
    expect(block).not.toBeNull();
    expect(block.querySelector('.md-code-lang').textContent).toBe('go');
    const copy = block.querySelector('button.md-code-copy');
    expect(copy).not.toBeNull();
    expect(copy.getAttribute('type')).toBe('button');
    expect(copy.textContent).toBe('Copy');
    expect(block.querySelector('pre code').textContent).toContain('fmt.Println("hi")');
  });

  test('omits the language label when no language is given', () => {
    const host = parse(renderMarkdown('```\nplain\n```'));
    expect(host.querySelector('.md-code-lang')).toBeNull();
    expect(host.querySelector('button.md-code-copy')).not.toBeNull();
  });

  test('never injects markup from a hostile language tag', () => {
    const host = parse(renderMarkdown('```go" onmouseover="alert(1)\ncode\n```'));
    const block = host.querySelector('.md-code-block');
    expect(block.querySelectorAll('*[onmouseover]')).toHaveLength(0);
    expect(host.innerHTML).not.toMatch(/onmouseover/i);
    // The class is not a valid language name, so it is dropped entirely.
    expect(host.querySelector('.md-code-lang')).toBeNull();
  });

  test('adds one copy button per code block', () => {
    const host = parse(renderMarkdown('```\na\n```\n\ntext\n\n```js\nb\n```'));
    expect(host.querySelectorAll('button.md-code-copy')).toHaveLength(2);
    expect(host.querySelectorAll('.md-code-block')).toHaveLength(2);
  });

  test('returns empty markup for blank sources', () => {
    expect(renderMarkdown('')).toBe('');
    expect(renderMarkdown('   \n  ')).toBe('');
    expect(renderMarkdown(null)).toBe('');
  });
});

describe('renderMarkdown isolation', () => {
  test('does not alter the global DOMPurify instance', () => {
    renderMarkdown('<input type="checkbox" checked>');
    // The private instance's hooks removed that input above; the shared default
    // instance must be unaffected.
    expect(DOMPurify.sanitize('<input type="checkbox" checked>')).toContain('input');
  });

  test('does not enable interactive task lists for other callers', () => {
    const host = parse(renderMarkdown('- [ ] a'));
    expect(host.querySelector('input').disabled).toBe(true);
  });
});

describe('copyCodeText', () => {
  test('writes the code without the trailing newline', async () => {
    const writes = [];
    const original = navigator.clipboard;
    Object.defineProperty(navigator, 'clipboard', {
      configurable: true,
      value: { writeText: (value) => (writes.push(value), Promise.resolve()) },
    });
    try {
      await copyCodeText('fmt.Println(1)\n');
      expect(writes).toEqual(['fmt.Println(1)']);
    } finally {
      Object.defineProperty(navigator, 'clipboard', { configurable: true, value: original });
    }
  });
});

describe('renderMarkdown fail-closed task lists', () => {
  test('a forged raw checkbox never shifts the interactive index mapping', () => {
    // The forged input is removed before indices are assigned, so the remaining
    // GFM checkbox keeps index 0 and stays interactive.
    const source = '<input type="checkbox">\n\n- [ ] real';
    const host = parse(renderMarkdown(source, { interactiveTasks: true }));
    const inputs = host.querySelectorAll('input');
    expect(inputs).toHaveLength(1);
    expect(inputs[0].getAttribute('data-task-index')).toBe('0');
    expect(inputs[0].disabled).toBe(false);
  });
});

describe('copyCodeText fallback', () => {
  test('falls back to selection copy when the clipboard rejects', async () => {
    const writes = [];
    const original = navigator.clipboard;
    Object.defineProperty(navigator, 'clipboard', {
      configurable: true,
      value: { writeText: () => Promise.reject(new Error('denied')) },
    });
    document.execCommand = (name) => (writes.push(name), true);
    try {
      await copyCodeText('x\n');
      expect(writes).toEqual(['copy']);
    } finally {
      Object.defineProperty(navigator, 'clipboard', { configurable: true, value: original });
      delete document.execCommand;
    }
  });

  test('rejects when the selection copy itself fails', async () => {
    const original = navigator.clipboard;
    Object.defineProperty(navigator, 'clipboard', { configurable: true, value: undefined });
    document.execCommand = () => false;
    try {
      await expect(copyCodeText('x')).rejects.toThrow();
    } finally {
      Object.defineProperty(navigator, 'clipboard', { configurable: true, value: original });
      delete document.execCommand;
    }
  });
});

describe('renderMarkdown nested task alignment', () => {
  test('same-line nested and lazily continued quote lists stay interactive', () => {
    for (const source of [
      '- - [ ] nested\n- [ ] next',
      '> before\nlazy\n> - [ ] item\n\n- [ ] next',
    ]) {
      const host = parse(renderMarkdown(source, { interactiveTasks: true }));
      const inputs = host.querySelectorAll('input');
      expect(inputs.length).toBeGreaterThan(0);
      expect(Array.from(inputs).every((input) => input.disabled === false)).toBe(true);
    }
  });
});
