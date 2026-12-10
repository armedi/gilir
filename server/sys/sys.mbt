///|
/// Minimal POSIX process helpers. File locking, atomic rename and chmod use
/// `moonbitlang/async/fs`; only the session, clock, pid, process-identity and
/// signal calls need C.
extern "C" fn gilir_setsid() -> Int32 = "gilir_setsid"

///|
extern "C" fn gilir_kill_group(pid : Int32, sig : Int32) -> Int32 = "gilir_kill_group"

///|
extern "C" fn gilir_getpid() -> Int32 = "gilir_getpid"

///|
extern "C" fn gilir_signal_process(pid : Int32, sig : Int32) -> Int32 = "gilir_signal_process"

///|
/// Spawn `argv` as the leader of a new process group with the given stdio
/// descriptors. The child starts with default signal dispositions, so a
/// service that ignores `SIGPIPE` does not hide it from hooks. Returns the
/// child pid, or a negative errno when it could not be started.
#borrow(argv, env)
extern "C" fn gilir_spawn_in_group(
  argv : Bytes,
  env : Bytes,
  stdin_fd : Int32,
  stdout_fd : Int32,
  stderr_fd : Int32,
) -> Int32 = "gilir_spawn_in_group"

///|
extern "C" fn gilir_monotonic_ms() -> Int64 = "gilir_monotonic_ms"

///|
extern "C" fn gilir_parent_pid(pid : Int32) -> Int32 = "gilir_parent_pid"

///|
extern "C" fn gilir_start_time(pid : Int32) -> Int64 = "gilir_start_time"

///|
pub const SIGTERM : Int32 = 15

///|
pub const SIGKILL : Int32 = 9

///|
pub const SIGINT : Int32 = 2

///|
/// Put the current process in a new session. Returns true on success.
pub fn setsid() -> Bool {
  gilir_setsid() == 0
}

///|
/// Send a signal to a whole process group. Returns true when delivered.
pub fn kill_group(pid : Int32, signal : Int32) -> Bool {
  gilir_kill_group(pid, signal) == 0
}

///|
/// The process id of the calling process.
pub fn getpid() -> Int32 {
  gilir_getpid()
}

///|
pub fn signal_process(pid : Int32, signal : Int32) -> Bool {
  gilir_signal_process(pid, signal) == 0
}

///|
/// Start `argv` as the leader of a new process group. `argv` and `env` are
/// NUL-separated, NUL-terminated blocks of UTF-8 entries; `env` entries are
/// `KEY=VALUE`. The caller owns the stdio descriptors and closes the child
/// ends once the child has started. Returns the child pid or a negative errno.
pub fn spawn_in_group(
  argv : Bytes,
  env : Bytes,
  stdin_fd : Int32,
  stdout_fd : Int32,
  stderr_fd : Int32,
) -> Int32 {
  gilir_spawn_in_group(argv, env, stdin_fd, stdout_fd, stderr_fd)
}

///|
/// A clock that never steps backwards, in milliseconds. Timeouts use it so a
/// wall-clock adjustment cannot lengthen or shorten a startup or stop budget.
/// It carries no absolute meaning; only differences are meaningful.
pub fn monotonic_ms() -> Int64 {
  let value = gilir_monotonic_ms()
  if value < 0L {
    // A platform without `CLOCK_MONOTONIC` still gets a usable elapsed time;
    // `@async.now` is the best remaining choice.
    @async.now()
  } else {
    value
  }
}

///|
/// The parent process id of `pid`, or `None` when it cannot be read.
pub fn parent_pid(pid : Int32) -> Int32? {
  let value = gilir_parent_pid(pid)
  if value < 0 {
    None
  } else {
    Some(value)
  }
}

///|
/// The OS start time of `pid` in clock ticks since boot, or `None` when it
/// cannot be read. Two readings of the same pid that differ mean the pid was
/// reused by a different process.
pub fn start_time(pid : Int32) -> Int64? {
  let value = gilir_start_time(pid)
  if value < 0L {
    None
  } else {
    Some(value)
  }
}
