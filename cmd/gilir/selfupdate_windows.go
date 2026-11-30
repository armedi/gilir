//go:build windows

package main

// directoryWritable reports false on Windows: self-update is ineligible there,
// so the platform never reaches a replacement attempt.
func directoryWritable(string) bool { return false }
