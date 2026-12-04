// @vitest-environment jsdom
import { describe, expect, test, vi } from 'vitest';

import { render } from '@solidjs/web';
import Markdown from '../components/Markdown';

function mount(component) {
  const host = document.createElement('div');
  document.body.append(host);
  const dispose = render(() => component, host);
  return { host, dispose };
}

function codeBlock(host) {
  return host.querySelector('.md-code-block');
}

describe('Markdown component', () => {
  test('renders sanitized markdown markup', () => {
    const { host, dispose } = mount(<Markdown source={'# Title\n\n- [ ] task'} />);
    expect(host.querySelector('h1').textContent).toBe('Title');
    expect(host.querySelector('input').disabled).toBe(true);
    dispose();
  });

  test('reports a task toggle through onToggleTask', () => {
    const toggles = [];
    const { host, dispose } = mount(
      <Markdown source={'- [ ] a\n- [x] b'} onToggleTask={(index) => toggles.push(index)} />,
    );
    const inputs = host.querySelectorAll('input');
    const click = new MouseEvent('click', { bubbles: true, cancelable: true });
    inputs[1].dispatchEvent(click);
    expect(toggles).toEqual([1]);
    // The browser's native toggle is cancelled; the source re-render owns state.
    expect(click.defaultPrevented).toBe(true);
    dispose();
  });

  test('leaves checkboxes non-interactive without a callback', () => {
    const toggles = [];
    const { host, dispose } = mount(<Markdown source={'- [ ] a'} />);
    const input = host.querySelector('input');
    expect(input.disabled).toBe(true);
    expect(input.classList.contains('task-checkbox')).toBe(false);
    input.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
    expect(toggles).toEqual([]);
    dispose();
  });

  test('copies a code block through the delegated button', async () => {
    const written = [];
    Object.defineProperty(navigator, 'clipboard', {
      configurable: true,
      value: { writeText: (value) => (written.push(value), Promise.resolve()) },
    });
    const { host, dispose } = mount(<Markdown source={'```go\nfmt.Println(1)\n```'} />);
    const button = codeBlock(host).querySelector('.md-code-copy');
    button.dispatchEvent(new MouseEvent('click', { bubbles: true }));
    await vi.waitFor(() => expect(button.textContent).toBe('Copied'));
    expect(written).toEqual(['fmt.Println(1)']);
    dispose();
  });

  test('does not toggle when the click lands outside the markdown body', () => {
    const toggles = [];
    const { host, dispose } = mount(
      <>
        <Markdown source={'- [ ] a'} onToggleTask={(index) => toggles.push(index)} />
        <button type="button" class="outside">
          outside
        </button>
      </>,
    );
    host
      .querySelector('.outside')
      .dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
    expect(toggles).toEqual([]);
    dispose();
  });
});
