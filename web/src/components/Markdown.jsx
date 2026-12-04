import { createMemo, createSignal, onCleanup } from 'solid-js';
import { copyCodeText, renderMarkdown } from '../markdown';

export default function Markdown(props) {
  let container;
  const timers = new Set();
  const [announcement, setAnnouncement] = createSignal('');

  const interactive = () => typeof props.onToggleTask === 'function';
  const html = createMemo(() => renderMarkdown(props.source, { interactiveTasks: interactive() }));

  onCleanup(() => {
    for (const timer of timers) clearTimeout(timer);
    timers.clear();
  });

  function later(callback, delay = 1600) {
    const timer = setTimeout(() => {
      timers.delete(timer);
      callback();
    }, delay);
    timers.add(timer);
  }

  function handleCopy(button) {
    const block = button.closest('.md-code-block');
    const text = block?.querySelector('pre')?.textContent ?? '';
    const reset = () => {
      if (button.isConnected) button.textContent = 'Copy';
    };
    // Ignore a late clipboard result if the button was replaced by a re-render
    // or the component was disposed while the async write was in flight.
    const settle = (label, message) => {
      if (!button.isConnected) return;
      button.textContent = label;
      setAnnouncement(message);
      later(reset);
    };
    try {
      Promise.resolve(copyCodeText(text)).then(
        () => settle('Copied', 'Code copied to clipboard.'),
        () => settle('Copy failed', 'Could not copy the code.'),
      );
    } catch {
      settle('Copy failed', 'Could not copy the code.');
    }
  }

  function handleClick(event) {
    const target = event.target;
    if (!(target instanceof Element) || !container?.contains(target)) return;

    const checkbox = target.closest('input.task-checkbox[data-task-index]');
    if (checkbox) {
      // The source Markdown owns the checked state; the browser's native toggle
      // is discarded and a re-render supplies the new markup.
      event.preventDefault();
      if (checkbox.disabled || !interactive()) return;
      const index = Number(checkbox.dataset.taskIndex);
      if (!Number.isInteger(index)) return;
      props.onToggleTask(index);
      // Re-rendering swaps the DOM, so keyboard focus has to be restored to the
      // same checkbox or Space would only work once.
      requestAnimationFrame(() => {
        container?.querySelector(`input.task-checkbox[data-task-index="${index}"]`)?.focus();
      });
      return;
    }

    const copy = target.closest('button.md-code-copy');
    if (copy) handleCopy(copy);
  }

  return (
    <>
      <div ref={container} class="markdown" innerHTML={html()} onClick={handleClick} />
      <span class="sr-only" role="status">
        {announcement()}
      </span>
    </>
  );
}
