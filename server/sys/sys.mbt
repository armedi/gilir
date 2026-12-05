///|
/// Minimal POSIX process helpers. File locking, atomic rename and chmod use
/// `moonbitlang/async/fs`; only process-group signalling needs C.
extern "C" fn gilir_setsid() -> Int32 = "gilir_setsid"

///|
extern "C" fn gilir_kill_group(pid : Int32, sig : Int32) -> Int32 = "gilir_kill_group"

///|
extern "C" fn gilir_signal_process(pid : Int32, sig : Int32) -> Int32 = "gilir_signal_process"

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
