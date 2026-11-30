//go:build unix

package main

import "syscall"

// directoryWritable reports whether dir accepts new entries using access(2)
// with W_OK (0x2). It only asks the kernel; it never creates a file, so
// `self-update --check` stays strictly read-only.
//
// A read-only check is advisory: another process can change permissions
// between the probe and the rename, and the rename still reports that failure.
func directoryWritable(dir string) bool {
	return syscall.Access(dir, 0x2) == nil
}
