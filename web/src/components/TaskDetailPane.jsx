import { Show, createEffect, createMemo, createSignal, createUniqueId, untrack } from 'solid-js';
import { command } from '../api';
import { clearDraft, draftKey, loadDraft, saveDraft } from '../drafts';
import { toggleTaskCheckbox } from '../markdown-tasks';
import {
  asArray,
  asText,
  errorText,
  formatDateTime,
  formatFullDateTime,
  parentStatus,
  safeHttpUrl,
  timeAttribute,
} from '../utils';
import { PriorityBadge, StatusBadge } from './Badges';
import ActivityFeed from './ActivityFeed';
import Markdown from './Markdown';
import { isBlocked } from '../tone';

// Banners explain the states that need a person, keyed by leaf status.
const BANNERS = {
  'waiting.input': {
    title: 'Waiting for input',
    sub: 'The OpenCode session is waiting for an answer. After 15 minutes Gilir frees its slot; answering resumes it.',
    link: true,
  },
  'waiting.idle': {
    title: 'Idle',
    sub: 'The session stopped without moving the task to review. After 15 minutes Gilir frees its slot.',
    link: true,
  },
  'blocked.timeout_input': {
    title: 'Timed out waiting for input',
    sub: 'Answer it in OpenCode and the task resumes by itself. It cannot be unblocked or reviewed meanwhile.',
    tone: 'blocked',
    link: true,
  },
  'blocked.timeout_idle': {
    title: 'Timed out idle',
    sub: 'Move it to review if the work is done, or unblock it for a fresh attempt.',
    tone: 'blocked',
    link: true,
  },
  failed: {
    title: 'Failed',
    sub: 'Retry to queue a fresh attempt in the same worktree.',
    tone: 'blocked',
  },
};

function focusEditor(editor, selectAll = false) {
  requestAnimationFrame(() => {
    if (!editor.isConnected || !editor.isContentEditable) return;
    editor.focus();
    const range = document.createRange();
    range.selectNodeContents(editor);
    if (!selectAll) range.collapse(false);
    const selection = window.getSelection();
    selection.removeAllRanges();
    selection.addRange(range);
  });
}

function focusSoon(target) {
  requestAnimationFrame(() => {
    const element = target();
    if (element?.isConnected) element.focus();
  });
}

export default function TaskDetailPane(props) {
  const titleErrorId = createUniqueId();
  const bodyId = createUniqueId();
  const bodyErrorId = createUniqueId();
  const bodyEditErrorId = createUniqueId();
  const commentId = createUniqueId();
  const commentErrorId = createUniqueId();
  let commentInput;
  let activeTaskKey = null;
  let activeBodyKey = null;
  let activeCommentKey = null;
  // Solid 2 commits signal writes on flush, so a read right after a write can
  // see the old value. Guard delete requests with a plain flag to stop double
  // submits from a double click.
  let deletePending = false;

  const [loadedTaskId, setLoadedTaskId] = createSignal(null);

  const [editingTitle, setEditingTitle] = createSignal(false);
  const [titleBusy, setTitleBusy] = createSignal(false);
  const [titleError, setTitleError] = createSignal(null);

  const [editingBody, setEditingBody] = createSignal(false);
  const [bodyMode, setBodyMode] = createSignal('write');
  const [bodyDraft, setBodyDraft] = createSignal('');
  const [bodyBase, setBodyBase] = createSignal('');
  const [bodyBusy, setBodyBusy] = createSignal(false);
  const [bodyError, setBodyError] = createSignal(null);
  let bodyInput;
  let editBodyButton;
  // The draft is the user's own once a keystroke or checkbox toggle pins it, and
  // polling must not overwrite it. A plain flag avoids the Solid 2 read-after-
  // write lag that a signal would introduce inside the polling effect.
  let bodyPinned = false;
  let bodySaving = false;
  // Incremented on every task load so an in-flight save can tell that the pane
  // moved on (left and returned to the same task ID) and must not apply its
  // result over a newer draft.
  let bodyGeneration = 0;
  // True once the user actually edits the body in this session. An untouched
  // editor must keep following the accepted server body (and must not rewrite a
  // CRLF body the textarea normalises to LF).
  let bodyTouched = false;
  // Holds the body we just saved so a stale poll snapshot cannot flash the old
  // text back before the server's response is visible.
  let pendingBody = null;
  let pendingUpdatedAt = null;

  const bodyDirty = () => bodyDraft() !== bodyBase();

  const [actionBusy, setActionBusy] = createSignal(null);
  const [comment, setComment] = createSignal('');
  const [commentError, setCommentError] = createSignal(null);

  const [confirmingDelete, setConfirmingDelete] = createSignal(false);
  const [deleteBusy, setDeleteBusy] = createSignal(false);
  const [deleteError, setDeleteError] = createSignal(null);
  let deleteButton;
  let confirmDeleteButton;

  const task = () => props.detail?.task;
  const status = () => asText(task()?.status);
  const inReview = () => status() === 'in-review';
  const blocked = () => isBlocked(task());
  const failed = () => status() === 'failed';
  const timedOutInput = () => status() === 'blocked.timeout_input';
  const timedOutIdle = () => status() === 'blocked.timeout_idle';
  const hasComment = () => comment().trim().length > 0;
  // Only queued or running tasks can be blocked; backlog is not queued.
  const blockable = () => ['todo', 'in-progress', 'waiting'].includes(parentStatus(status()));
  const commentOnly = () => !blockable() && !inReview() && !blocked() && !failed();
  // A manual block with an open attempt resumes its running session when
  // unblocked; every other unblock re-queues the task.
  const resumesSession = () => status() === 'blocked.manual' && Boolean(props.detail?.attempt);
  const sessionUrl = () => {
    const sessions = asArray(props.detail?.sessions);
    return sessions.length > 0 ? safeHttpUrl(sessions[sessions.length - 1].url) : null;
  };
  const banner = () => {
    if (status() === 'blocked.manual') {
      return {
        title: 'Blocked',
        tone: 'blocked',
        sub: resumesSession()
          ? 'Unblock it to let the running session continue, or add a comment.'
          : 'This task is not dispatched until it is unblocked. Add a comment or unblock it.',
      };
    }
    if (inReview()) {
      return {
        title: 'Ready for review',
        sub: 'Approve as-is, or describe what needs to change to re-queue for dispatch.',
      };
    }
    return BANNERS[status()] || null;
  };

  const projectName = createMemo(() => {
    const current = task();
    if (!current) return '';
    const found = asArray(props.projects).find(
      (project) => String(project.id) === String(current.project_id),
    );
    return found ? found.name : `Project #${current.project_id}`;
  });

  function loadTaskState(current) {
    activeTaskKey = `task:${current.id}`;
    activeBodyKey = draftKey('task-body', current.id);
    activeCommentKey = draftKey('comment', current.id);

    setEditingTitle(false);
    setTitleBusy(false);
    setTitleError(null);

    const baseBody = asText(current.body);
    const storedBody = loadDraft(activeBodyKey);
    if (typeof storedBody === 'string' && storedBody === baseBody) {
      // A draft that matches the saved body carries no information and would
      // resurface as "unsaved" after a later server edit, so drop it now.
      clearDraft(activeBodyKey);
    }
    const hasBodyDraft = typeof storedBody === 'string' && storedBody !== baseBody;
    setBodyBase(baseBody);
    setBodyDraft(hasBodyDraft ? storedBody : baseBody);
    // A stored draft never auto-opens the editor: it surfaces in View mode with
    // the "Unsaved changes" bar so returning to a task is not a mode switch.
    bodyPinned = hasBodyDraft;
    bodyTouched = false;
    setEditingBody(false);
    setBodyMode('write');
    setBodyBusy(false);
    setBodyError(null);
    pendingBody = null;
    pendingUpdatedAt = null;
    bodySaving = false;
    bodyGeneration += 1;

    const storedComment = loadDraft(activeCommentKey);
    setComment(typeof storedComment === 'string' ? storedComment : '');
    setCommentError(null);
    setActionBusy(null);
    setConfirmingDelete(false);
    setDeleteBusy(false);
    setDeleteError(null);
    setLoadedTaskId(String(current.id));
  }

  // Follow live updates into the draft, but never while the user is editing and
  // never over an unsaved local draft. Reading the editor state through
  // `untrack` keeps typing from re-running this effect.
  createEffect(
    () => task(),
    (current) => {
      if (!current) return;
      if (loadedTaskId() !== String(current.id)) {
        loadTaskState(current);
        return;
      }
      const incoming = asText(current.body);
      if (pendingBody !== null) {
        if (incoming !== pendingBody && String(current.updated_at) === pendingUpdatedAt) return;
        pendingBody = null;
        pendingUpdatedAt = null;
      }
      setBodyBase(incoming);
      untrack(() => {
        if (bodyPinned) {
          if (bodyDraft() === incoming) {
            bodyPinned = false;
            bodyTouched = false;
            if (activeBodyKey) clearDraft(activeBodyKey);
          }
          return;
        }
        // An untouched editor follows the accepted server body so Save cannot
        // submit stale text over a concurrent update. A touched editor keeps the
        // user's draft until they save or discard.
        if (!editingBody() || !bodyTouched) setBodyDraft(incoming);
      });
    },
  );

  function startTitleEdit() {
    const current = task();
    if (!current || titleBusy()) return;
    setTitleError(null);
    setEditingTitle(true);
  }

  function cancelTitleEdit() {
    setTitleError(null);
    setEditingTitle(false);
  }

  async function saveTitle(event) {
    if (titleBusy() || !editingTitle()) return;
    const current = task();
    if (!current || loadedTaskId() !== String(current.id)) return;
    const editor = event.currentTarget;
    const next = editor.innerText.replace(/[\r\n]+/g, ' ').trim();
    if (!next) {
      cancelTitleEdit();
      return;
    }
    if (next === asText(current.title)) {
      setEditingTitle(false);
      setTitleError(null);
      return;
    }
    const taskId = current.id;
    const taskKey = activeTaskKey;
    setTitleBusy(true);
    setTitleError(null);
    try {
      await command('task.update', { id: taskId, title: next });
      if (activeTaskKey === taskKey) {
        setEditingTitle(false);
        props.notify('Title updated');
      }
    } catch (requestError) {
      if (activeTaskKey === taskKey) {
        setTitleError(errorText(requestError));
        requestAnimationFrame(() => {
          if (editor.isConnected) editor.focus();
        });
      }
    } finally {
      if (activeTaskKey === taskKey) setTitleBusy(false);
    }
  }

  function handleTitleKeyDown(event) {
    if (titleBusy() || event.isComposing || event.keyCode === 229) return;
    if (event.key === 'Enter') {
      event.preventDefault();
      saveTitle(event);
    } else if (event.key === 'Escape') {
      event.preventDefault();
      cancelTitleEdit();
    }
  }

  function startBodyEdit() {
    const current = task();
    if (!current || bodyBusy()) return;
    setBodyError(null);
    setBodyMode('write');
    setEditingBody(true);
    requestAnimationFrame(() => {
      if (!bodyInput?.isConnected) return;
      bodyInput.focus();
      const end = bodyInput.value.length;
      bodyInput.setSelectionRange(end, end);
    });
  }

  function updateBody(value) {
    setBodyDraft(value);
    setBodyError(null);
    // The draft is the user's own whenever it diverges from the accepted server
    // body (not the raw prop, which can lag a save).
    const changed = value !== bodyBase();
    bodyPinned = changed;
    if (changed) bodyTouched = true;
    if (!activeBodyKey) return;
    if (changed) saveDraft(activeBodyKey, value);
    else clearDraft(activeBodyKey);
  }

  // Checkbox clicks in View mode edit the draft only: they update localStorage
  // and surface the "Unsaved changes" bar. Saving stays explicit.
  function toggleBodyTask(index) {
    if (bodyBusy() || editingBody()) return;
    const next = toggleTaskCheckbox(bodyDraft(), index);
    if (next !== bodyDraft()) updateBody(next);
  }

  function discardBody() {
    if (bodyBusy()) return;
    if (activeBodyKey) clearDraft(activeBodyKey);
    bodyPinned = false;
    bodyTouched = false;
    setBodyDraft(bodyBase());
    setBodyError(null);
    setEditingBody(false);
    setBodyMode('write');
    focusSoon(() => editBodyButton);
  }

  async function saveBody() {
    if (bodyBusy() || bodySaving) return;
    const current = task();
    if (!current || loadedTaskId() !== String(current.id)) return;
    // While the textarea is mounted it is the source of truth, but only if the
    // user actually typed. An untouched editor keeps the accepted server body so
    // a concurrent update is not overwritten with stale text (and CRLF bodies
    // the textarea normalises to LF are not "changed" by merely opening them).
    let next = bodyDraft();
    if (editingBody() && bodyInput?.isConnected && bodyTouched) next = bodyInput.value;
    if (next === bodyBase()) {
      discardBody();
      return;
    }
    const taskId = current.id;
    const taskKey = activeTaskKey;
    const bodyKey = activeBodyKey;
    const generation = bodyGeneration;
    const submitted = next;
    bodySaving = true;
    setBodyBusy(true);
    setBodyError(null);
    try {
      const updated = await command('task.update', { id: taskId, body: submitted });
      // Only the load that started this save may apply its result and clear the
      // draft. Leaving and returning to the same task bumps the generation, so a
      // draft typed after the return is neither wiped nor visually discarded.
      if (generation === bodyGeneration) {
        if (bodyKey && loadDraft(bodyKey) === submitted) clearDraft(bodyKey);
        const accepted = updated && typeof updated.body === 'string' ? updated.body : submitted;
        bodyPinned = false;
        bodyTouched = false;
        // With the command's response present there is no stale snapshot to
        // guard against; otherwise hold the saved text until a poll confirms it.
        pendingBody = updated ? null : accepted;
        pendingUpdatedAt = updated ? null : String(current.updated_at);
        setBodyBase(accepted);
        setBodyDraft(accepted);
        setEditingBody(false);
        setBodyMode('write');
        props.notify('Body updated');
        focusSoon(() => editBodyButton);
      }
    } catch (requestError) {
      if (activeTaskKey === taskKey) {
        setBodyError(errorText(requestError));
      }
    } finally {
      bodySaving = false;
      if (activeTaskKey === taskKey) setBodyBusy(false);
    }
  }

  function handleBodyEditorKeyDown(event) {
    if (bodyBusy() || event.isComposing || event.keyCode === 229) return;
    if ((event.metaKey || event.ctrlKey) && event.key === 'Enter') {
      event.preventDefault();
      saveBody();
    } else if (event.key === 'Escape') {
      event.preventDefault();
      discardBody();
    }
  }

  function updateComment(value) {
    setComment(value);
    setCommentError(null);
    if (!activeCommentKey) return;
    if (value) saveDraft(activeCommentKey, value);
    else clearDraft(activeCommentKey);
  }

  async function submitComment(event) {
    event?.preventDefault();
    if (actionBusy() !== null) return;
    const current = task();
    if (!current) return;
    const message = comment().trim();
    if (!message) {
      setCommentError('Enter a comment.');
      commentInput?.focus();
      return;
    }
    const taskId = current.id;
    const taskKey = activeTaskKey;
    const commentKey = activeCommentKey;
    setActionBusy('comment');
    setCommentError(null);
    try {
      await command('task.comment', { id: taskId, message });
      if (commentKey) clearDraft(commentKey);
      if (activeTaskKey === taskKey) {
        setComment('');
        props.notify('Comment added');
      }
    } catch (requestError) {
      if (activeTaskKey === taskKey) {
        setCommentError(errorText(requestError));
      }
    } finally {
      if (activeTaskKey === taskKey) setActionBusy(null);
    }
  }

  async function runReview(approve) {
    if (actionBusy() !== null) return;
    const current = task();
    if (!current) return;
    const message = comment().trim();

    if (!approve && !message) {
      setCommentError('Explain what needs to change before requesting changes.');
      commentInput?.focus();
      return;
    }

    const taskId = current.id;
    const taskKey = activeTaskKey;
    const commentKey = activeCommentKey;
    setActionBusy(approve ? 'approve' : 'changes');
    setCommentError(null);
    try {
      // The review message is part of the review command so the server records
      // it as a comment and enforces it for request-changes from every client.
      const args = { id: taskId, approve };
      if (message) args.message = message;
      await command('task.review', args);
      if (message && commentKey) clearDraft(commentKey);
      if (message && activeTaskKey === taskKey) setComment('');
      if (activeTaskKey === taskKey) {
        props.notify(approve ? 'Task approved' : 'Changes requested');
      }
    } catch (requestError) {
      if (activeTaskKey === taskKey) {
        setCommentError(errorText(requestError));
      }
    } finally {
      if (activeTaskKey === taskKey) setActionBusy(null);
    }
  }

  // Blocking requires a message because it is the record of why the task
  // stopped; unblocking accepts an optional one. Both run through the wire
  // command so the store enforces the status rules for every client.
  async function runBlock(unblock) {
    if (actionBusy() !== null) return;
    const current = task();
    if (!current) return;
    const message = comment().trim();

    if (!unblock && !message) {
      setCommentError('Explain why this task is blocked.');
      commentInput?.focus();
      return;
    }

    const taskId = current.id;
    const taskKey = activeTaskKey;
    const commentKey = activeCommentKey;
    setActionBusy(unblock ? 'unblock' : 'block');
    setCommentError(null);
    try {
      const args = { id: taskId };
      if (message) args.message = message;
      await command(unblock ? 'task.unblock' : 'task.block', args);
      if (message && commentKey) clearDraft(commentKey);
      if (message && activeTaskKey === taskKey) setComment('');
      if (activeTaskKey === taskKey) {
        props.notify(unblock ? 'Task unblocked' : 'Task blocked');
      }
    } catch (requestError) {
      if (activeTaskKey === taskKey) {
        setCommentError(errorText(requestError));
      }
    } finally {
      if (activeTaskKey === taskKey) setActionBusy(null);
    }
  }

  // Comment rows own their editor state. Errors propagate so the row can keep
  // its draft and show them inline.
  // runMove requests a plain status change; the store's state machine decides
  // whether it is allowed and closes an idle attempt when it is.
  async function runMove(nextStatus, notice) {
    if (actionBusy() !== null) return;
    const current = task();
    if (!current) return;
    const taskKey = activeTaskKey;
    setActionBusy('move');
    setCommentError(null);
    try {
      await command('task.update', { id: current.id, status: nextStatus });
      if (activeTaskKey === taskKey) props.notify(notice);
    } catch (requestError) {
      if (activeTaskKey === taskKey) setCommentError(errorText(requestError));
    } finally {
      if (activeTaskKey === taskKey) setActionBusy(null);
    }
  }

  async function mutateComment(name, commentId, args, notice) {
    const current = task();
    if (!current || loadedTaskId() !== String(current.id)) {
      throw new Error('This task is not loaded yet.');
    }
    const taskKey = activeTaskKey;
    await command(name, { id: current.id, comment_id: commentId, ...args });
    if (activeTaskKey === taskKey) props.notify(notice);
  }

  const editComment = (commentId, message) =>
    mutateComment('task.comment.edit', commentId, { message }, 'Comment updated');
  const removeComment = (commentId) =>
    mutateComment('task.comment.remove', commentId, {}, 'Comment removed');

  function startDelete() {
    const current = task();
    if (!current || deleteBusy() || deletePending) return;
    setDeleteError(null);
    setConfirmingDelete(true);
    focusSoon(() => confirmDeleteButton);
  }

  function cancelDelete() {
    if (deleteBusy() || deletePending) return;
    setDeleteError(null);
    setConfirmingDelete(false);
    focusSoon(() => deleteButton);
  }

  // Deletes are irreversible, so the request runs against the ID captured when
  // the action started: a poll that swaps in another task mid-request must not
  // retarget it. Errors stay attached to that task and only surface while it is
  // still the loaded one.
  async function removeTask() {
    if (deletePending) return;
    const current = task();
    if (!current || loadedTaskId() !== String(current.id)) return;
    const taskId = current.id;
    const taskKey = activeTaskKey;
    deletePending = true;
    setDeleteBusy(true);
    setDeleteError(null);
    try {
      await props.onDelete(taskId);
    } catch (requestError) {
      if (activeTaskKey === taskKey) {
        setDeleteError(errorText(requestError));
        focusSoon(() => confirmDeleteButton);
      }
    } finally {
      deletePending = false;
      if (activeTaskKey === taskKey) setDeleteBusy(false);
    }
  }

  function handleConfirmDeleteKeyDown(event) {
    if (deleteBusy() || event.key !== 'Escape') return;
    event.preventDefault();
    cancelDelete();
  }

  function handleCommentKeyDown(event) {
    if ((event.metaKey || event.ctrlKey) && event.key === 'Enter') {
      event.preventDefault();
      if (hasComment()) submitComment();
    }
  }

  return (
    <section class="center-panel" aria-label="Task stream">
      <div class="mobile-back-bar">
        <button class="btn btn-ghost btn-sm" type="button" onClick={props.onBack}>
          ← Queue
        </button>
        <button
          class="btn btn-secondary btn-sm"
          type="button"
          onClick={props.onOpenMobileInspector}
        >
          Inspector
        </button>
      </div>

      <header class="center-header">
        <div class="center-header-inner">
          <div class="center-head-main">
            <Show
              when={editingTitle() && loadedTaskId() === String(task()?.id)}
              fallback={
                <Show
                  when={task()}
                  fallback={<h2 class="center-title">Task {props.taskId ?? ''}</h2>}
                >
                  {(current) => (
                    <button
                      type="button"
                      class="center-title inline-title-trigger"
                      title="Click to edit title"
                      onClick={startTitleEdit}
                    >
                      {current().title || 'Untitled task'}
                    </button>
                  )}
                </Show>
              }
            >
              <div class="inline-title-edit">
                <div
                  ref={(editor) => {
                    editor.textContent = asText(task()?.title).replace(/[\r\n]+/g, ' ');
                    focusEditor(editor, true);
                  }}
                  class="center-title inline-title-textbox"
                  data-placeholder="Untitled task"
                  role="textbox"
                  aria-label="Task title"
                  aria-multiline="false"
                  contenteditable={titleBusy() ? 'false' : 'plaintext-only'}
                  aria-readonly={titleBusy()}
                  onInput={() => setTitleError(null)}
                  onKeyDown={handleTitleKeyDown}
                  onBlur={saveTitle}
                  aria-describedby={titleError() ? titleErrorId : undefined}
                />
                <Show when={titleError()}>
                  <p id={titleErrorId} class="field-error" role="alert">
                    {titleError()}
                  </p>
                </Show>
              </div>
            </Show>

            <Show when={task()}>
              {(current) => (
                <div class="center-meta">
                  <span class="center-id">{props.taskId}</span>
                  <StatusBadge value={current().status} />
                  <PriorityBadge value={current().priority} />
                  <Show when={projectName()}>
                    <span class="center-project">{projectName()}</span>
                  </Show>
                  <span>
                    Updated{' '}
                    <time
                      datetime={timeAttribute(current().updated_at)}
                      title={formatFullDateTime(current().updated_at)}
                    >
                      {formatDateTime(current().updated_at)}
                    </time>
                  </span>
                </div>
              )}
            </Show>
          </div>

          <div class="center-head-actions">
            <Show when={task() && !confirmingDelete()}>
              <button
                ref={deleteButton}
                class="btn btn-ghost btn-sm"
                type="button"
                aria-label={`Delete task ${props.taskId}`}
                onClick={startDelete}
                disabled={deleteBusy()}
              >
                Delete
              </button>
            </Show>

            <button
              class="panel-icon-btn"
              type="button"
              aria-label="Close task"
              title="Close task"
              onClick={props.onClose}
            >
              <svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
                <path
                  d="M4 4L12 12M12 4L4 12"
                  stroke="currentColor"
                  stroke-width="1.6"
                  stroke-linecap="round"
                />
              </svg>
            </button>
          </div>
        </div>

        <Show when={confirmingDelete()}>
          <div class="center-header-inner task-delete-confirm">
            <div
              class="confirm-inline"
              role="group"
              aria-label={`Confirm deletion of task ${props.taskId}`}
              onKeyDown={handleConfirmDeleteKeyDown}
            >
              <span class="confirm-text">Delete task {props.taskId}?</span>
              <button
                ref={confirmDeleteButton}
                class="btn btn-danger btn-sm"
                type="button"
                aria-label={`Confirm deletion of task ${props.taskId}`}
                onClick={removeTask}
                disabled={deleteBusy()}
              >
                {deleteBusy() ? 'Deleting…' : 'Confirm delete'}
              </button>
              <button
                class="btn btn-ghost btn-sm"
                type="button"
                onClick={cancelDelete}
                disabled={deleteBusy()}
              >
                Cancel
              </button>
            </div>
          </div>
        </Show>

        <Show when={deleteError()}>
          <div class="inline-alert task-delete-error" role="alert">
            <span>{deleteError()}</span>
          </div>
        </Show>
      </header>

      <Show when={props.error}>
        <div class="banner warning" role="alert">
          <span>
            {props.detail ? 'Live updates paused. ' : 'Could not load this task. '}
            {props.error}
          </span>
          <button class="btn btn-ghost btn-sm" type="button" onClick={props.onRetry}>
            Retry
          </button>
        </div>
      </Show>

      <Show when={props.loading && !props.detail}>
        <div class="pane-empty" role="status">
          <p>Loading task…</p>
        </div>
      </Show>

      <Show when={!props.loading && !props.detail && !props.error}>
        <div class="pane-empty">
          <h2>Task unavailable</h2>
          <p>This task could not be loaded from the local queue.</p>
          <button class="btn btn-secondary" type="button" onClick={props.onRetry}>
            Retry
          </button>
        </div>
      </Show>

      <Show when={props.detail}>
        {(detail) => {
          const current = () => detail().task;
          return (
            <div class="center-scroll">
              <div class="stream-column">
                <section class="task-body-block" aria-label="Task body">
                  <Show when={loadedTaskId() === String(current().id)}>
                    <Show
                      when={editingBody()}
                      fallback={
                        <div class="task-body-view-wrap">
                          <div class="task-body-head">
                            <Show when={!bodyDirty()}>
                              <button
                                ref={editBodyButton}
                                class="btn btn-ghost btn-sm"
                                type="button"
                                aria-label="Edit task body"
                                onClick={startBodyEdit}
                                disabled={bodyBusy()}
                              >
                                Edit
                              </button>
                            </Show>
                          </div>

                          <Show when={bodyDirty()}>
                            <div
                              class="task-body-unsaved"
                              role="group"
                              aria-label="Unsaved body changes"
                            >
                              <span class="task-body-unsaved-label" role="status">
                                Unsaved changes
                              </span>
                              <div class="action-group">
                                <button
                                  class="btn btn-primary btn-sm"
                                  type="button"
                                  onClick={saveBody}
                                  disabled={bodyBusy()}
                                >
                                  {bodyBusy() ? 'Saving…' : 'Save'}
                                </button>
                                <button
                                  class="btn btn-secondary btn-sm"
                                  type="button"
                                  onClick={startBodyEdit}
                                  disabled={bodyBusy()}
                                >
                                  Edit
                                </button>
                                <button
                                  class="btn btn-ghost btn-sm"
                                  type="button"
                                  onClick={discardBody}
                                  disabled={bodyBusy()}
                                >
                                  Discard
                                </button>
                              </div>
                            </div>
                          </Show>
                          <Show
                            when={bodyDraft().trim()}
                            fallback={
                              <button
                                type="button"
                                class="task-body-placeholder"
                                onClick={startBodyEdit}
                                disabled={bodyBusy()}
                              >
                                Add a body…
                              </button>
                            }
                          >
                            <div class="task-body-view">
                              <Markdown
                                source={bodyDraft()}
                                onToggleTask={bodyBusy() ? undefined : toggleBodyTask}
                              />
                            </div>
                          </Show>

                          <Show when={bodyError()}>
                            <p id={bodyErrorId} class="field-error" role="alert">
                              {bodyError()}
                            </p>
                          </Show>
                        </div>
                      }
                    >
                      <div
                        class="composer-box task-body-editor"
                        onKeyDown={handleBodyEditorKeyDown}
                      >
                        <div class="task-body-editor-tabs">
                          <div
                            class="segmented segmented-compact"
                            role="group"
                            aria-label="Body mode"
                          >
                            <button
                              type="button"
                              aria-pressed={bodyMode() === 'write' ? 'true' : 'false'}
                              class={['segmented-item', { active: bodyMode() === 'write' }]}
                              onClick={() => setBodyMode('write')}
                            >
                              Write
                            </button>
                            <button
                              type="button"
                              aria-pressed={bodyMode() === 'preview' ? 'true' : 'false'}
                              class={['segmented-item', { active: bodyMode() === 'preview' }]}
                              onClick={() => setBodyMode('preview')}
                            >
                              Preview
                            </button>
                          </div>
                        </div>

                        <label class="sr-only" for={bodyId}>
                          Task body
                        </label>
                        <textarea
                          ref={bodyInput}
                          id={bodyId}
                          class="composer-textarea task-body-textarea"
                          rows="8"
                          value={bodyDraft()}
                          hidden={bodyMode() === 'preview'}
                          placeholder="Add a body…"
                          onInput={(event) => updateBody(event.currentTarget.value)}
                          disabled={bodyBusy()}
                          aria-invalid={bodyError() ? 'true' : undefined}
                          aria-describedby={bodyError() ? bodyEditErrorId : undefined}
                        />

                        <Show when={bodyMode() === 'preview'}>
                          <div class="markdown-preview-well task-body-preview">
                            <Show
                              when={bodyDraft().trim()}
                              fallback={<p class="muted-small">Nothing to preview yet.</p>}
                            >
                              <Markdown source={bodyDraft()} />
                            </Show>
                          </div>
                        </Show>

                        <div class="composer-toolbar">
                          <span class="composer-hint">
                            Markdown supported · ⌘↵ to save · Esc to cancel
                          </span>
                          <div class="action-group">
                            <button
                              class="btn btn-ghost btn-sm"
                              type="button"
                              onClick={discardBody}
                              disabled={bodyBusy()}
                            >
                              Cancel
                            </button>
                            <button
                              class="btn btn-primary btn-sm"
                              type="button"
                              onClick={saveBody}
                              disabled={bodyBusy()}
                            >
                              {bodyBusy() ? 'Saving…' : 'Save'}
                            </button>
                          </div>
                        </div>
                      </div>

                      <Show when={bodyError()}>
                        <p id={bodyEditErrorId} class="field-error" role="alert">
                          {bodyError()}
                        </p>
                      </Show>
                    </Show>
                  </Show>
                </section>

                <section
                  class={[
                    'composer-section',
                    { 'is-review': inReview(), 'is-blocked': blocked() || failed() },
                  ]}
                  aria-label={
                    blocked() ? 'Blocked task' : inReview() ? 'Review and comment' : 'Add comment'
                  }
                >
                  <Show when={banner()}>
                    {(current) => (
                      <div class="composer-review-head">
                        <span
                          class={[
                            'composer-review-title',
                            { 'is-blocked': current().tone === 'blocked' },
                          ]}
                        >
                          {current().title}
                        </span>
                        <span class="composer-review-sub">
                          <Show when={task()?.status_detail}>
                            <span class="composer-status-detail">{task().status_detail}</span>{' '}
                          </Show>
                          {current().sub}
                          <Show when={current().link && sessionUrl()}>
                            {' '}
                            <a href={sessionUrl()} target="_blank" rel="noopener noreferrer">
                              Open in OpenCode ↗
                            </a>
                          </Show>
                        </span>
                      </div>
                    )}
                  </Show>

                  <form class="composer-form" onSubmit={submitComment}>
                    <label class="sr-only" for={commentId}>
                      {blocked()
                        ? 'Block comment'
                        : inReview()
                          ? 'Review comment'
                          : 'Add a comment'}
                    </label>
                    <div
                      class={['composer-box', { 'is-review': inReview(), 'is-blocked': blocked() }]}
                    >
                      <textarea
                        ref={commentInput}
                        id={commentId}
                        class="composer-textarea"
                        rows="3"
                        value={comment()}
                        onInput={(event) => updateComment(event.currentTarget.value)}
                        onKeyDown={handleCommentKeyDown}
                        placeholder={
                          blocked()
                            ? 'Explain what is blocked, or what unblocked this task…'
                            : inReview()
                              ? 'Write review notes or explain what needs to change…'
                              : 'Add a comment or instructions for the next agent run…'
                        }
                        disabled={actionBusy() !== null}
                      />
                      <div class="composer-toolbar">
                        <span class="composer-hint">
                          <Show
                            when={(inReview() || blockable()) && !hasComment()}
                            fallback="Markdown supported · ⌘↵ to comment"
                          >
                            {inReview()
                              ? 'Add a comment to request changes'
                              : 'Explain why it is blocked'}
                          </Show>
                        </span>
                        <div class="action-group">
                          <button
                            class={['btn btn-sm', commentOnly() ? 'btn-primary' : 'btn-ghost']}
                            type="submit"
                            disabled={actionBusy() !== null || !hasComment()}
                          >
                            {actionBusy() === 'comment' ? 'Sending…' : 'Comment'}
                          </button>

                          <Show when={blockable()}>
                            <button
                              class="btn btn-secondary btn-sm"
                              type="button"
                              onClick={() => runBlock(false)}
                              disabled={actionBusy() !== null || !hasComment()}
                              title={hasComment() ? 'Block this task' : 'Explain the block first'}
                            >
                              {actionBusy() === 'block' ? 'Blocking…' : 'Block'}
                            </button>
                          </Show>

                          <Show when={inReview()}>
                            <button
                              class="btn btn-secondary btn-sm"
                              type="button"
                              onClick={() => runReview(false)}
                              disabled={actionBusy() !== null || !hasComment()}
                              title={
                                hasComment()
                                  ? 'Send comment and re-queue task'
                                  : 'Write what needs to change first'
                              }
                            >
                              {actionBusy() === 'changes' ? 'Requesting…' : 'Request changes'}
                            </button>
                            <button
                              class="btn btn-primary btn-sm"
                              type="button"
                              onClick={() => runReview(true)}
                              disabled={actionBusy() !== null}
                            >
                              {actionBusy() === 'approve' ? 'Approving…' : 'Approve'}
                            </button>
                          </Show>

                          <Show when={timedOutIdle()}>
                            <button
                              class="btn btn-secondary btn-sm"
                              type="button"
                              onClick={() => runMove('in-review', 'Moved to review')}
                              disabled={actionBusy() !== null}
                              title="The work is done: close the idle session and review it"
                            >
                              {actionBusy() === 'move' ? 'Moving…' : 'Move to in-review'}
                            </button>
                          </Show>

                          <Show when={failed()}>
                            <button
                              class="btn btn-primary btn-sm"
                              type="button"
                              onClick={() => runMove('todo', 'Task re-queued')}
                              disabled={actionBusy() !== null}
                              title="Queue this task for a fresh attempt"
                            >
                              {actionBusy() === 'move' ? 'Re-queueing…' : 'Retry'}
                            </button>
                          </Show>

                          <Show when={blocked()}>
                            <button
                              class="btn btn-primary btn-sm"
                              type="button"
                              onClick={() => runBlock(true)}
                              disabled={actionBusy() !== null || timedOutInput()}
                              title={
                                timedOutInput()
                                  ? 'Answer the pending question or permission in OpenCode instead'
                                  : resumesSession()
                                    ? 'Clear the block and let the running session continue'
                                    : 'Clear the block and re-queue this task'
                              }
                            >
                              {actionBusy() === 'unblock'
                                ? 'Unblocking…'
                                : resumesSession()
                                  ? 'Unblock'
                                  : 'Unblock & re-queue'}
                            </button>
                          </Show>
                        </div>
                      </div>
                    </div>
                    <Show when={commentError()}>
                      <p id={commentErrorId} class="field-error" role="alert">
                        {commentError()}
                      </p>
                    </Show>
                  </form>
                </section>

                <section class="stream-section" aria-labelledby="stream-activity-heading">
                  <div class="stream-section-head">
                    <h3 id="stream-activity-heading" class="stream-heading">
                      Activity & comments
                    </h3>
                    <span class="muted-small">
                      {detail().activity.length}{' '}
                      {detail().activity.length === 1 ? 'event' : 'events'}
                    </span>
                  </div>
                  <ActivityFeed
                    activity={detail().activity}
                    onEditComment={editComment}
                    onRemoveComment={removeComment}
                  />
                </section>
              </div>
            </div>
          );
        }}
      </Show>
    </section>
  );
}
