import DOMPurify from 'dompurify';
import { Marked } from 'marked';
import { taskCheckboxOffsetsFromTokens } from './markdown-tasks';

// Everything that can execute, navigate, or reach the network is forbidden.
// `input` is deliberately absent: GFM task lists need a checkbox input, and the
// sanitize hooks below remove every input that marked did not generate.
const FORBIDDEN_TAGS = [
  'script',
  'style',
  'iframe',
  'object',
  'embed',
  'form',
  'button',
  'textarea',
  'select',
  'option',
  'link',
  'meta',
  'base',
  'img',
  'picture',
  'source',
  'video',
  'audio',
  'svg',
  'math',
];

const FORBIDDEN_ATTRIBUTES = ['style', 'srcset', 'poster', 'background', 'srcdoc'];

const CODE_LANGUAGE = /(?:^|\s)language-([A-Za-z0-9_+#.-]{1,32})(?=\s|$)/;

const renderer = {
  checkbox(token) {
    const context = currentContext;
    if (!context) return '';
    const index = context.count;
    context.count += 1;
    // The per-render nonce lets the sanitize hook tell checkboxes marked
    // generated from checkbox inputs typed directly into the Markdown source.
    return `<input type="checkbox" name="${context.nonce}" value="${index}"${
      token.checked ? ' checked=""' : ''
    }> `;
  },
};

const markdown = new Marked({ async: false, breaks: true, gfm: true, renderer });

let purify = null;
let hooksInstalled = false;
let currentContext = null;

function createPurifier() {
  if (purify) return purify;
  purify = DOMPurify(typeof window === 'undefined' ? undefined : window);
  return purify;
}

function nonce() {
  const bytes = new Uint8Array(12);
  if (typeof crypto !== 'undefined' && typeof crypto.getRandomValues === 'function') {
    crypto.getRandomValues(bytes);
  } else {
    for (let index = 0; index < bytes.length; index += 1) {
      bytes[index] = Math.floor(Math.random() * 256);
    }
  }
  return `gilir-task-${Array.from(bytes, (byte) => byte.toString(16).padStart(2, '0')).join('')}`;
}

function installHooks() {
  if (hooksInstalled) return;
  const instance = createPurifier();

  instance.addHook('uponSanitizeElement', (node, data) => {
    const context = currentContext;
    if (!context || data.tagName !== 'input') return;
    if (node.getAttribute?.('name') !== context.nonce) return;
    const raw = node.getAttribute('value');
    if (!/^\d+$/.test(raw || '')) return;
    context.trusted.set(node, {
      index: Number(raw),
      checked: node.hasAttribute('checked'),
    });
  });

  instance.addHook('afterSanitizeAttributes', (node) => {
    const context = currentContext;
    if (node.nodeName === 'INPUT') {
      const trusted = context?.trusted.get(node);
      if (!trusted) {
        node.remove();
        return;
      }
      for (const attribute of Array.from(node.attributes)) {
        node.removeAttribute(attribute.name);
      }
      node.setAttribute('type', 'checkbox');
      node.setAttribute('data-task-index', String(trusted.index));
      if (trusted.checked) node.setAttribute('checked', '');
      if (!context.interactive) node.setAttribute('disabled', '');
      return;
    }
    if (node.nodeName !== 'A') return;
    const href = node.getAttribute('href');
    if (!href) {
      node.removeAttribute('target');
    } else if (/^https?:\/\//i.test(href)) {
      node.setAttribute('target', '_blank');
    } else {
      node.removeAttribute('target');
    }
    node.setAttribute('rel', 'noopener noreferrer');
  });

  hooksInstalled = true;
}

function leadingCheckbox(item) {
  let node = item.firstElementChild;
  if (!node) return null;
  if (node.nodeName === 'P') node = node.firstElementChild;
  return node?.nodeName === 'INPUT' && node.getAttribute('type') === 'checkbox' ? node : null;
}

function checkboxLabel(item) {
  const clone = item.cloneNode(true);
  for (const nested of clone.querySelectorAll('ul, ol')) nested.remove();
  const text = (clone.textContent || '').replace(/\s+/g, ' ').trim();
  return text.length > 120 ? `${text.slice(0, 117)}…` : text;
}

// Decorate sanitized, inert DOM with structure the renderer needs. Everything is
// built with DOM APIs and static class names, never by splicing HTML strings, so
// it cannot reintroduce markup the sanitizer removed.
function decorate(root, interactive) {
  const listItems = Array.from(root.querySelectorAll('li'));
  for (let index = 0; index < listItems.length; index += 1) {
    const item = listItems[index];
    const checkbox = leadingCheckbox(item);
    if (!checkbox) continue;
    item.classList.add('task-list-item');
    item.parentElement?.classList.add('contains-task-list');
    if (interactive) checkbox.classList.add('task-checkbox');
    if (!checkbox.getAttribute('aria-label')) {
      checkbox.setAttribute('aria-label', checkboxLabel(item) || `Task ${index + 1}`);
    }
  }

  for (const pre of Array.from(root.querySelectorAll('pre'))) {
    if (pre.parentElement?.classList.contains('md-code-block')) continue;
    const code = pre.querySelector('code');
    const match = CODE_LANGUAGE.exec(code?.getAttribute('class') || '');
    const language = match ? match[1] : '';
    if (code && !match && code.className) code.removeAttribute('class');
    if (language) pre.classList.add(`language-${language}`);

    const wrapper = document.createElement('div');
    wrapper.className = 'md-code-block';

    const head = document.createElement('div');
    head.className = 'md-code-head';
    if (language) {
      const label = document.createElement('span');
      label.className = 'md-code-lang';
      label.textContent = language;
      head.append(label);
    }

    const copy = document.createElement('button');
    copy.type = 'button';
    copy.className = 'md-code-copy';
    copy.textContent = 'Copy';
    copy.setAttribute('aria-label', language ? `Copy ${language} code` : 'Copy code');
    head.append(copy);

    pre.replaceWith(wrapper);
    wrapper.append(head, pre);
  }
}

export function renderMarkdown(source, options = {}) {
  if (typeof source !== 'string' || !source.trim()) return '';
  installHooks();
  const tokens = markdown.lexer(source);
  const offsets = options.interactiveTasks ? taskCheckboxOffsetsFromTokens(source, tokens) : null;

  currentContext = {
    nonce: nonce(),
    count: 0,
    trusted: new WeakMap(),
    // Fail closed: only offer interactive checkboxes when every rendered
    // checkbox maps back to a source marker one-to-one.
    interactive: Boolean(options.interactiveTasks) && offsets !== null,
  };

  try {
    const html = markdown.parser(tokens);
    // Fail closed: if the rendered checkbox count disagrees with the number of
    // source markers we could map, no checkbox may be interactive. Toggling an
    // index past the real list would otherwise edit the wrong item.
    if (currentContext.interactive && currentContext.count !== offsets.length) {
      currentContext.interactive = false;
    }
    const fragment = createPurifier().sanitize(html, {
      USE_PROFILES: { html: true },
      FORBID_TAGS: FORBIDDEN_TAGS,
      FORBID_ATTR: FORBIDDEN_ATTRIBUTES,
      ALLOW_DATA_ATTR: false,
      RETURN_DOM_FRAGMENT: true,
    });
    decorate(fragment, currentContext.interactive);
    const host = document.createElement('div');
    host.append(fragment);
    return host.innerHTML;
  } finally {
    currentContext = null;
  }
}

// Copy the raw text of a code block. `navigator.clipboard` needs a secure
// context and can still reject; the textarea fallback keeps the button useful.
function legacyCopy(value) {
  const scratch = document.createElement('textarea');
  scratch.value = value;
  scratch.setAttribute('readonly', '');
  scratch.className = 'sr-only';
  document.body.append(scratch);
  try {
    scratch.select();
    // execCommand reports success through its return value; a false result
    // means the clipboard did not change.
    if (!document.execCommand('copy')) throw new Error('copy_failed');
  } finally {
    scratch.remove();
  }
}

export function copyCodeText(text) {
  const value = String(text ?? '').replace(/\n$/, '');
  if (navigator.clipboard?.writeText) {
    // Fall back to the selection copy only when the async API is unavailable or
    // rejects (permissions, unfocused document), not on success.
    return navigator.clipboard.writeText(value).catch(() => legacyCopy(value));
  }
  try {
    legacyCopy(value);
    return Promise.resolve();
  } catch (error) {
    return Promise.reject(error);
  }
}
