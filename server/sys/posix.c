#include <errno.h>
#include <fcntl.h>
#include <moonbit.h>
#include <signal.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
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

