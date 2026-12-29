package main

import (
	"io"
	"net"
	"os"
	"strings"
	"testing"
	"time"
)

// captureStderr redirects os.Stderr for the duration of fn and returns what
// was written. The helper logs connection errors to stderr.
func captureStderr(t *testing.T, fn func()) string {
	t.Helper()
	old := os.Stderr
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatalf("pipe: %v", err)
	}
	os.Stderr = w
	defer func() {
		os.Stderr = old
		_ = r.Close()
		_ = w.Close()
	}()

	fn()

	// Give the handler goroutine time to observe EOF and log (or not).
	time.Sleep(500 * time.Millisecond)
	if err := w.Close(); err != nil {
		t.Fatalf("close stderr pipe: %v", err)
	}
	out, err := io.ReadAll(r)
	if err != nil {
		t.Fatalf("read stderr: %v", err)
	}
	return string(out)
}

// TestCleanDisconnectDoesNotLogReadError pins the regression where a normal
// client disconnect was logged as "read error: read header: EOF".
//
// readFrame wraps io.ReadFull's error with fmt.Errorf("...: %w", err), so the
// old `err != io.EOF` comparison never matched the wrapped error and every
// clean disconnect produced a spurious stderr line.
func TestCleanDisconnectDoesNotLogReadError(t *testing.T) {
	sockPath := "/tmp/vn-helper-clean-eof-test.sock"
	_ = os.Remove(sockPath)
	defer os.Remove(sockPath)

	backend := newTestBackend(t)
	go func() {
		if err := listenAndServe(sockPath, backend); err != nil {
			t.Errorf("listen: %v", err)
		}
	}()
	time.Sleep(200 * time.Millisecond)

	out := captureStderr(t, func() {
		conn, err := net.Dial("unix", sockPath)
		if err != nil {
			t.Fatalf("dial: %v", err)
		}
		// Connect and close without sending a frame: a clean EOF.
		_ = conn.Close()
	})

	if strings.Contains(out, "read error") {
		t.Fatalf("clean disconnect was logged as a read error: %q", out)
	}
}

// TestPartialFrameIsStillLogged guards the other side of the fix: a truncated
// frame is a real protocol error and must still be reported.
func TestPartialFrameIsStillLogged(t *testing.T) {
	sockPath := "/tmp/vn-helper-partial-frame-test.sock"
	_ = os.Remove(sockPath)
	defer os.Remove(sockPath)

	backend := newTestBackend(t)
	go func() {
		if err := listenAndServe(sockPath, backend); err != nil {
			t.Errorf("listen: %v", err)
		}
	}()
	time.Sleep(200 * time.Millisecond)

	out := captureStderr(t, func() {
		conn, err := net.Dial("unix", sockPath)
		if err != nil {
			t.Fatalf("dial: %v", err)
		}
		// Write only half of the 4-byte length prefix, then close.
		_, _ = conn.Write([]byte{0x00, 0x00})
		_ = conn.Close()
	})

	if !strings.Contains(out, "read error") {
		t.Fatalf("partial frame was not logged: %q", out)
	}
}
