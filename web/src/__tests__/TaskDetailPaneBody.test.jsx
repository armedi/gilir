// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, test, vi } from 'vitest';
import { createSignal } from 'solid-js';
import { render } from '@solidjs/web';
import { draftKey } from '../drafts';
import TaskDetailPane from '../components/TaskDetailPane';

const command = vi.fn();
vi.mock('../api', () => ({
  command: (...args) => command(...args),
  ACTOR: 'user',
}));

let notify;

function makeDetail(overrides = {}) {
  return {
    task: {
      id: 7,
      title: 'Write docs',
      body: '- [ ] one\n- [x] two',
      status: 'todo',
      priority: 'medium',
      updated_at: '2026-01-01T00:00:00Z',
      project_id: 1,
      ...overrides,
    },
    activity: [],
    sessions: [],
    attempt: null,
  };
}

const baseProps = {
  taskId: 'GILIR-7',
  projects: [{ id: 1, name: 'Gilir' }],
  loading: false,
  error: null,
  onRetry: () => {},
  onBack: () => {},
  onClose: () => {},
  onOpenMobileInspector: () => {},
  onDelete: async () => {},
};

let mounted = [];

function mount(detail) {
  const host = document.createElement('div');
  document.body.append(host);
  const [current, setCurrent] = createSignal(detail);
  const dispose = render(
    () => <TaskDetailPane {...baseProps} detail={current()} notify={notify} />,
    host,
  );
  const entry = {
    host,
    setDetail: async (next) => {
      setCurrent(next);
      await flush();
    },
    dispose: () => {
      dispose();
      host.remove();
    },
  };
  mounted.push(entry);
  return entry;
}

// Solid 2 commits signal writes on the next flush, so every interaction is
// followed by a macrotask before the DOM assertions run.
const flush = () => new Promise((resolve) => setTimeout(resolve, 5));

async function click(element) {
  if (!element) throw new Error('click target missing');
  element.click();
  await flush();
}

function findButton(host, text) {
  return Array.from(host.querySelectorAll('button')).find(
    (button) => button.textContent.trim() === text,
  );
}

async function enterEdit(host) {
  await click(findButton(host, 'Edit'));
}

function getTextarea(host) {
  return host.querySelector('textarea.task-body-textarea');
}

async function typeInto(textarea, value) {
  textarea.value = value;
  textarea.dispatchEvent(new Event('input', { bubbles: true }));
  await flush();
}

async function keydown(target, init) {
  target.dispatchEvent(new KeyboardEvent('keydown', { bubbles: true, ...init }));
  await flush();
}

function bodyText(host) {
  return host.querySelector('.task-body-view .markdown')?.textContent ?? '';
}

function unsavedBar(host) {
  return host.querySelector('.task-body-unsaved');
}

beforeEach(() => {
  window.localStorage.clear();
  command.mockReset();
  notify = vi.fn();
});

afterEach(() => {
  for (const entry of mounted) entry.dispose();
  mounted = [];
  document.body.innerHTML = '';
});

describe('TaskDetailPane body view mode', () => {
  test('renders markdown instead of plain text by default', () => {
    const { host } = mount(makeDetail());
    expect(host.querySelector('.task-body-view .markdown')).not.toBeNull();
    expect(host.querySelector('[contenteditable]')).toBeNull();
    expect(getTextarea(host)).toBeNull();
    expect(bodyText(host)).toContain('one');
    expect(unsavedBar(host)).toBeNull();
  });

  test('shows the Add a body placeholder for an empty body', () => {
    const { host } = mount(makeDetail({ body: '' }));
    const placeholder = host.querySelector('.task-body-placeholder');
    expect(placeholder.textContent).toContain('Add a body…');
    expect(host.querySelector('.task-body-view')).toBeNull();
  });

  test('clicking the placeholder opens edit mode directly', async () => {
    const { host } = mount(makeDetail({ body: '' }));
    await click(host.querySelector('.task-body-placeholder'));
    expect(getTextarea(host)).not.toBeNull();
  });

  test('the Edit button opens edit mode with the saved body', async () => {
    const { host } = mount(makeDetail());
    await enterEdit(host);
    const textarea = getTextarea(host);
    expect(textarea).not.toBeNull();
    expect(textarea.value).toBe('- [ ] one\n- [x] two');
  });

  test('clicking the rendered body does not enter edit mode', async () => {
    const { host } = mount(makeDetail());
    await click(host.querySelector('.task-body-view'));
    expect(getTextarea(host)).toBeNull();
  });

  test('a stored draft lands in view mode with the unsaved bar', () => {
    window.localStorage.setItem(draftKey('task-body', 7), JSON.stringify('- [ ] draft'));
    const { host } = mount(makeDetail());
    expect(getTextarea(host)).toBeNull();
    expect(unsavedBar(host)).not.toBeNull();
    expect(bodyText(host)).toContain('draft');
  });

  test('a stored draft identical to the saved body shows no unsaved bar', () => {
    window.localStorage.setItem(draftKey('task-body', 7), JSON.stringify('- [ ] one\n- [x] two'));
    const { host } = mount(makeDetail());
    expect(unsavedBar(host)).toBeNull();
  });

  test('the unsaved bar offers Save, Edit and Discard', () => {
    window.localStorage.setItem(draftKey('task-body', 7), JSON.stringify('- [ ] draft'));
    const { host } = mount(makeDetail());
    const bar = unsavedBar(host);
    expect(bar.textContent).toContain('Unsaved changes');
    for (const action of ['Save', 'Edit', 'Discard']) {
      expect(
        Array.from(bar.querySelectorAll('button')).some((b) => b.textContent.trim() === action),
      ).toBe(true);
    }
  });

  test('edit from the unsaved bar continues the draft', async () => {
    window.localStorage.setItem(draftKey('task-body', 7), JSON.stringify('- [ ] draft'));
    const { host } = mount(makeDetail());
    const bar = unsavedBar(host);
    await click(
      Array.from(bar.querySelectorAll('button')).find((b) => b.textContent.trim() === 'Edit'),
    );
    expect(getTextarea(host).value).toBe('- [ ] draft');
  });

  test('Discard clears the draft and restores the saved body', async () => {
    window.localStorage.setItem(draftKey('task-body', 7), JSON.stringify('- [ ] draft'));
    const { host } = mount(makeDetail());
    const bar = unsavedBar(host);
    await click(
      Array.from(bar.querySelectorAll('button')).find((b) => b.textContent.trim() === 'Discard'),
    );
    expect(window.localStorage.getItem(draftKey('task-body', 7))).toBeNull();
    expect(unsavedBar(host)).toBeNull();
    expect(bodyText(host)).toContain('one');
  });
});

describe('TaskDetailPane checkbox toggles', () => {
  test('toggling a checkbox updates the draft, persists it, and shows the bar', async () => {
    const { host } = mount(makeDetail());
    const inputs = host.querySelectorAll('.task-body-view input');
    expect(inputs).toHaveLength(2);
    await click(inputs[0]);
    expect(command).not.toHaveBeenCalled();
    expect(unsavedBar(host)).not.toBeNull();
    expect(window.localStorage.getItem(draftKey('task-body', 7))).toBe(
      JSON.stringify('- [x] one\n- [x] two'),
    );
  });

  test('toggling back to the saved body clears the bar and the draft', async () => {
    const { host } = mount(makeDetail());
    await click(host.querySelectorAll('.task-body-view input')[0]);
    await click(host.querySelectorAll('.task-body-view input')[0]);
    expect(unsavedBar(host)).toBeNull();
    expect(window.localStorage.getItem(draftKey('task-body', 7))).toBeNull();
  });

  test('checkboxes inside fenced code never toggle the source', async () => {
    const body = '```md\n- [ ] code\n```\n\n- [ ] real';
    const { host } = mount(makeDetail({ body }));
    const inputs = host.querySelectorAll('.task-body-view input');
    expect(inputs).toHaveLength(1);
    await click(inputs[0]);
    expect(window.localStorage.getItem(draftKey('task-body', 7))).toBe(
      JSON.stringify('```md\n- [ ] code\n```\n\n- [x] real'),
    );
  });

  test('checkboxes are disabled while the body is busy', async () => {
    let resolve;
    command.mockImplementation(() => new Promise((done) => (resolve = done)));
    const { host } = mount(makeDetail());
    await click(host.querySelectorAll('.task-body-view input')[0]);
    await click(findButton(host, 'Save'));
    expect(host.querySelector('.task-body-view input').disabled).toBe(true);
    resolve({});
    await flush();
  });
});

describe('TaskDetailPane edit mode', () => {
  test('preview renders the draft read-only', async () => {
    const { host } = mount(makeDetail());
    await enterEdit(host);
    await click(
      Array.from(host.querySelectorAll('.segmented-item')).find(
        (item) => item.textContent.trim() === 'Preview',
      ),
    );
    const preview = host.querySelector('.task-body-preview');
    expect(preview.querySelector('.markdown')).not.toBeNull();
    const inputs = preview.querySelectorAll('input');
    expect(inputs).toHaveLength(2);
    expect(Array.from(inputs).every((input) => input.disabled)).toBe(true);
    expect(Array.from(inputs).every((input) => input.classList.contains('task-checkbox'))).toBe(
      false,
    );
  });

  test('typing persists a draft and Cancel restores the saved body', async () => {
    const { host } = mount(makeDetail());
    await enterEdit(host);
    await typeInto(getTextarea(host), '- [ ] changed');
    expect(window.localStorage.getItem(draftKey('task-body', 7))).toBe(
      JSON.stringify('- [ ] changed'),
    );
    await click(findButton(host, 'Cancel'));
    expect(getTextarea(host)).toBeNull();
    expect(window.localStorage.getItem(draftKey('task-body', 7))).toBeNull();
    expect(bodyText(host)).toContain('one');
  });

  test('Escape discards the draft', async () => {
    const { host } = mount(makeDetail());
    await enterEdit(host);
    await typeInto(getTextarea(host), '- [ ] changed');
    await keydown(getTextarea(host), { key: 'Escape' });
    expect(getTextarea(host)).toBeNull();
    expect(bodyText(host)).toContain('one');
  });

  test('Escape is ignored while composing', async () => {
    const { host } = mount(makeDetail());
    await enterEdit(host);
    await typeInto(getTextarea(host), '- [ ] changed');
    await keydown(getTextarea(host), { key: 'Escape', isComposing: true });
    expect(getTextarea(host)).not.toBeNull();
  });

  test('Save sends task.update and clears the draft', async () => {
    command.mockResolvedValue({});
    const { host } = mount(makeDetail());
    await enterEdit(host);
    await typeInto(getTextarea(host), '- [ ] saved');
    await click(findButton(host, 'Save'));
    await vi.waitFor(() => expect(command).toHaveBeenCalled());
    expect(command).toHaveBeenCalledWith('task.update', { id: 7, body: '- [ ] saved' });
    await vi.waitFor(() => expect(getTextarea(host)).toBeNull());
    expect(window.localStorage.getItem(draftKey('task-body', 7))).toBeNull();
    expect(notify).toHaveBeenCalledWith('Body updated');
  });

  test('⌘↵ saves the draft', async () => {
    command.mockResolvedValue({});
    const { host } = mount(makeDetail());
    await enterEdit(host);
    await typeInto(getTextarea(host), '- [ ] shortcut');
    await keydown(getTextarea(host), { key: 'Enter', metaKey: true });
    await vi.waitFor(() => expect(command).toHaveBeenCalledTimes(1));
    expect(command).toHaveBeenCalledWith('task.update', { id: 7, body: '- [ ] shortcut' });
  });

  test('saving an unchanged body makes no request and exits cleanly', async () => {
    const { host } = mount(makeDetail());
    await enterEdit(host);
    await click(findButton(host, 'Save'));
    expect(command).not.toHaveBeenCalled();
    expect(getTextarea(host)).toBeNull();
  });

  test('a failed save keeps edit mode and shows an error', async () => {
    command.mockRejectedValue(new Error('nope'));
    const { host } = mount(makeDetail());
    await enterEdit(host);
    await typeInto(getTextarea(host), '- [ ] fail');
    await click(findButton(host, 'Save'));
    await vi.waitFor(() => expect(host.querySelector('[role="alert"]')).not.toBeNull());
    expect(getTextarea(host)).not.toBeNull();
  });

  test('a slow save is not double-submitted by a second click', async () => {
    let resolve;
    command.mockImplementation(() => new Promise((done) => (resolve = done)));
    const { host } = mount(makeDetail());
    await enterEdit(host);
    await typeInto(getTextarea(host), '- [ ] once');
    findButton(host, 'Save').click();
    findButton(host, 'Save').click();
    await flush();
    expect(command).toHaveBeenCalledTimes(1);
    resolve({});
    await flush();
  });
});

describe('TaskDetailPane polling', () => {
  test('a poll keeps an in-progress editor draft', async () => {
    const { host, setDetail } = mount(makeDetail());
    await enterEdit(host);
    await typeInto(getTextarea(host), '- [ ] mine');
    await setDetail(makeDetail({ body: '- [ ] server', updated_at: '2026-01-02T00:00:00Z' }));
    expect(getTextarea(host).value).toBe('- [ ] mine');
  });

  test('a poll with a new body updates a clean draft while not editing', async () => {
    const { host, setDetail } = mount(makeDetail({ body: 'one' }));
    await setDetail(makeDetail({ body: 'two', updated_at: '2026-01-03T00:00:00Z' }));
    expect(bodyText(host)).toContain('two');
  });

  test('a poll never overwrites a pinned checkbox draft', async () => {
    const { host, setDetail } = mount(makeDetail());
    await click(host.querySelectorAll('.task-body-view input')[0]);
    await setDetail(makeDetail({ body: '- [ ] server', updated_at: '2026-01-04T00:00:00Z' }));
    expect(unsavedBar(host)).not.toBeNull();
    expect(window.localStorage.getItem(draftKey('task-body', 7))).toBe(
      JSON.stringify('- [x] one\n- [x] two'),
    );
  });

  test('a stored draft does not reopen the editor when switching back to a task', async () => {
    const { host, setDetail } = mount(makeDetail());
    window.localStorage.setItem(draftKey('task-body', 7), JSON.stringify('- [ ] mine'));
    await click(host.querySelectorAll('.task-body-view input')[0]);
    await setDetail(makeDetail({ id: 8, body: 'other', updated_at: '2026-01-05T00:00:00Z' }));
    await setDetail(makeDetail());
    expect(getTextarea(host)).toBeNull();
    expect(unsavedBar(host)).not.toBeNull();
  });
});

describe('TaskDetailPane review regressions', () => {
  test('an untouched editor does not overwrite a concurrent server update', async () => {
    command.mockResolvedValue({});
    const { host, setDetail } = mount(makeDetail({ body: 'old' }));
    await enterEdit(host);
    await setDetail(makeDetail({ body: 'new', updated_at: '2026-02-01T00:00:00Z' }));
    // The untouched editor should now reflect the accepted server body.
    expect(getTextarea(host).value).toBe('new');
    await click(findButton(host, 'Save'));
    expect(command).not.toHaveBeenCalled();
    expect(bodyText(host)).toContain('new');
  });

  test('saving and reopening compares against the saved body, not a stale prop', async () => {
    const updated = makeDetail({ body: 'saved', updated_at: '2026-03-01T00:00:00Z' }).task;
    command.mockResolvedValue(updated);
    const { host } = mount(makeDetail({ body: 'old' }));
    await enterEdit(host);
    await typeInto(getTextarea(host), 'saved');
    await click(findButton(host, 'Save'));
    await vi.waitFor(() => expect(getTextarea(host)).toBeNull());
    expect(unsavedBar(host)).toBeNull();
    await enterEdit(host);
    expect(getTextarea(host).value).toBe('saved');
    await click(findButton(host, 'Cancel'));
    expect(unsavedBar(host)).toBeNull();
  });

  test('an untouched CRLF body is not rewritten on Save', async () => {
    const { host } = mount(makeDetail({ body: 'line one\r\nline two' }));
    await enterEdit(host);
    await click(findButton(host, 'Save'));
    expect(command).not.toHaveBeenCalled();
    expect(getTextarea(host)).toBeNull();
  });

  test('a stored draft equal to the saved body is dropped on load', () => {
    window.localStorage.setItem(draftKey('task-body', 7), JSON.stringify('- [ ] one\n- [x] two'));
    mount(makeDetail());
    expect(window.localStorage.getItem(draftKey('task-body', 7))).toBeNull();
  });

  test('a save that finishes after leaving and returning keeps the newer draft', async () => {
    let resolve;
    command.mockImplementation(() => new Promise((done) => (resolve = done)));
    const { host, setDetail } = mount(makeDetail());
    await enterEdit(host);
    await typeInto(getTextarea(host), 'first draft');
    await click(findButton(host, 'Save'));
    // Leave to another task and come back while the save is still pending.
    await setDetail(makeDetail({ id: 8, body: 'other', updated_at: '2026-04-01T00:00:00Z' }));
    await setDetail(makeDetail({ updated_at: '2026-04-02T00:00:00Z' }));
    await enterEdit(host);
    await typeInto(getTextarea(host), 'second draft');
    resolve({ id: 7, body: 'first draft', updated_at: '2026-04-03T00:00:00Z' });
    await flush();
    // The late save must not wipe the newer draft or force the editor closed.
    expect(window.localStorage.getItem(draftKey('task-body', 7))).toBe(
      JSON.stringify('second draft'),
    );
    expect(getTextarea(host)).not.toBeNull();
    expect(getTextarea(host).value).toBe('second draft');
  });
});
