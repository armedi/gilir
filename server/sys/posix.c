#include <errno.h>
#include <fcntl.h>
#include <moonbit.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>


int gilir_setsid(void) {
  if (setsid() < 0) {
    return -errno;
  }
  return 0;
}

int gilir_kill_group(long pid, int sig) {
  if (pid <= 0) {
    return -EINVAL;
  }
  if (kill(-(pid_t)pid, sig) != 0) {
    return -errno;
  }
  return 0;
}

int gilir_signal_process(long pid, int sig) {
  if (pid <= 0) {
    return -EINVAL;
  }
  if (kill((pid_t)pid, sig) != 0) {
    return -errno;
  }
  return 0;
}

/* Split a NUL-separated, NUL-terminated block into a NULL-terminated vector.
 * The strings stay inside the caller's buffer; `posix_spawn` only reads them. */
static char **gilir_split_block(moonbit_bytes_t block, int32_t length) {
  int32_t entries = 0;
  for (int32_t i = 0; i < length; ++i) {
    if (block[i] == 0) {
      ++entries;
    }
  }
  char **vector = (char **)malloc(sizeof(char *) * (entries + 1));
  if (!vector) {
    return NULL;
  }
  int32_t index = 0;
  int32_t start = 0;
  for (int32_t i = 0; i < length; ++i) {
    if (block[i] == 0) {
      vector[index++] = (char *)block + start;
      start = i + 1;
    }
  }
  vector[index] = NULL;
  return vector;
}

static void gilir_make_blocking(int32_t fd) {
  int flags = fcntl(fd, F_GETFL, 0);
  if (flags >= 0) {
    fcntl(fd, F_SETFL, flags & ~O_NONBLOCK);
  }
}

/* Spawn a hook command as the leader of a fresh process group. The caller can
 * then signal the whole tree with `kill(-pid, ...)`; stdio is taken from the
 * given descriptors. Returns the child pid, or a negative errno on failure. */
int32_t gilir_spawn_in_group(
  moonbit_bytes_t argv_block,
  moonbit_bytes_t env_block,
  int32_t stdin_fd,
  int32_t stdout_fd,
  int32_t stderr_fd
) {
  int32_t argv_len = Moonbit_array_length(argv_block);
  int32_t env_len = Moonbit_array_length(env_block);
  char **argv = gilir_split_block(argv_block, argv_len);
  char **envp = gilir_split_block(env_block, env_len);
  if (!argv || !envp || argv[0] == NULL) {
    free(argv);
    free(envp);
    return -EINVAL;
  }
  /* The child reads and writes its stdio like any ordinary program, so the
   * descriptors it inherits must be blocking even though the service uses
   * them asynchronously. */
  gilir_make_blocking(stdin_fd);
  gilir_make_blocking(stdout_fd);
  gilir_make_blocking(stderr_fd);

  posix_spawn_file_actions_t actions;
  posix_spawn_file_actions_init(&actions);
  posix_spawn_file_actions_adddup2(&actions, stdin_fd, 0);
  posix_spawn_file_actions_adddup2(&actions, stdout_fd, 1);
  posix_spawn_file_actions_adddup2(&actions, stderr_fd, 2);

  posix_spawnattr_t attr;
  posix_spawnattr_init(&attr);
  /* Clear an inherited signal mask (worker threads block signals). Inherited
   * dispositions survive exec only for ignored signals, which is what a Go
   * child sees too; caught handlers already reset. SIGPIPE is the exception:
   * the runtime ignores it for its own sockets, while a Go child starts with
   * the default handler, so a hook writing to a closed pipe dies like main's. */
  sigset_t mask;
  sigemptyset(&mask);
  sigset_t defaults;
  sigemptyset(&defaults);
  sigaddset(&defaults, SIGPIPE);
  posix_spawnattr_setsigmask(&attr, &mask);
  posix_spawnattr_setsigdefault(&attr, &defaults);
#ifdef POSIX_SPAWN_SETPGROUP
  posix_spawnattr_setpgroup(&attr, 0);
#endif
  posix_spawnattr_setflags(
    &attr,
    POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
#ifdef POSIX_SPAWN_SETPGROUP
      | POSIX_SPAWN_SETPGROUP
#endif
  );

  pid_t pid = 0;
  int rc;
  if (strchr(argv[0], '/')) {
    rc = posix_spawn(&pid, argv[0], &actions, &attr, argv, envp);
  } else {
    rc = posix_spawnp(&pid, argv[0], &actions, &attr, argv, envp);
  }
  posix_spawn_file_actions_destroy(&actions);
  posix_spawnattr_destroy(&attr);
  free(argv);
  free(envp);
  if (rc != 0) {
    return -rc;
  }
  return (int32_t)pid;
}

int gilir_getpid(void) {
  return (int)getpid();
}

/// Milliseconds from a clock that never steps backwards, for timeouts that
/// must not be shortened or lengthened by a wall-clock adjustment.
long long gilir_monotonic_ms(void) {
#ifdef CLOCK_MONOTONIC
  struct timespec ts;
  if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
    return -1;
  }
  return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
#else
  return -1;
#endif
}

/// The parent process id of `pid`, or -1 when it cannot be read.
///
/// A launcher uses this before signalling the worker it spawned: a pid that
/// was reaped and reused belongs to another parent, so it must never be
/// signalled. Platforms without /proc report -1 and the caller skips the
/// signal, which is safe because the worker enforces its own startup
/// deadline.
long gilir_parent_pid(long pid) {
#ifdef __linux__
  char path[64];
  snprintf(path, sizeof(path), "/proc/%ld/stat", pid);
  FILE *file = fopen(path, "r");
  if (file == NULL) {
    return -1;
  }
  char line[1024];
  if (fgets(line, sizeof(line), file) == NULL) {
    fclose(file);
    return -1;
  }
  fclose(file);
  // The command name is parenthesised and may itself contain spaces and
  // parentheses, so the fields after it start at the last ')'.
  char *close = NULL;
  for (char *cursor = line; *cursor != '\0'; cursor++) {
    if (*cursor == ')') {
      close = cursor;
    }
  }
  if (close == NULL) {
    return -1;
  }
  // After `)`: state, ppid, ...
  char state = 0;
  long ppid = -1;
  if (sscanf(close + 1, " %c %ld", &state, &ppid) != 2) {
    return -1;
  }
  return ppid;
#else
  (void)pid;
  return -1;
#endif
}

/// The OS start time of `pid` in clock ticks since boot, or -1 when it cannot
/// be read. Comparing it with the value captured at spawn distinguishes the
/// original child from a reused pid.
long long gilir_start_time(long pid) {
#ifdef __linux__
  char path[64];
  snprintf(path, sizeof(path), "/proc/%ld/stat", pid);
  FILE *file = fopen(path, "r");
  if (file == NULL) {
    return -1;
  }
  char line[2048];
  if (fgets(line, sizeof(line), file) == NULL) {
    fclose(file);
    return -1;
  }
  fclose(file);
  char *close = NULL;
  for (char *cursor = line; *cursor != '\0'; cursor++) {
    if (*cursor == ')') {
      close = cursor;
    }
  }
  if (close == NULL) {
    return -1;
  }
  // Fields after `)`: state(3) ppid(4) pgrp(5) session(6) tty(7) tpgid(8)
  // flags(9) minflt(10) cminflt(11) majflt(12) cmajflt(13) utime(14)
  // stime(15) cutime(16) cstime(17) priority(18) nice(19) num_threads(20)
  // itrealvalue(21) starttime(22).
  char state = 0;
  long ppid = -1;
  long long start = -1;
  if (sscanf(close + 1,
             " %c %ld %*d %*d %*d %*d %*d %*d %*d %*d %*d %*d %*d %*d %*d %*d "
             "%*d %*d %*d %*lld",
             &state, &ppid, &start) != 3) {
    return -1;
  }
  return start;
#else
  (void)pid;
  return -1;
#endif
}
