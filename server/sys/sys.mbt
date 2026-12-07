///|
/// Minimal POSIX process helpers. File locking, atomic rename and chmod use
/// `moonbitlang/async/fs`; only process-group signalling needs C.
extern "C" fn gilir_setsid() -> Int32 = "gilir_setsid"

///|
extern "C" fn gilir_kill_group(pid : Int32, sig : Int32) -> Int32 = "gilir_kill_group"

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

