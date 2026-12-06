#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

int gilir_setsid(void) {
  if (setsid() < 0) {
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
