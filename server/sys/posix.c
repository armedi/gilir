#include <errno.h>
#include <signal.h>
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
