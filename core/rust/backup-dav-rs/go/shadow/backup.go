// Package backup runs the Go original and the Rust port of `internal/backup/dav.go` side by side. Generated
// by rust-anything: import it in place of github.com/VOD-Studio/ArkClash/core/internal/backup. RUST_ANYTHING_MODE=old|shadow|new.
package backup

import (
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"reflect"
	"strings"
	"sync/atomic"

	orig "github.com/VOD-Studio/ArkClash/core/internal/backup"
	port "rust-anything.local/backup_dav_rs"
)

var mode = func() string {
	if os.Getenv("RUST_ANYTHING_UNIT_BACKUP_DAV") == "original" {
		return "old"
	}
	if m := os.Getenv("RUST_ANYTHING_MODE"); m != "" {
		return m
	}
	return "shadow"
}()

// Calls and Mismatches count shadowed calls.
var Calls, Mismatches atomic.Int64

// convert moves a value between the original's and the wrapper's identical types.
func convert[T any](v any) T {
	var out T
	if text, err := json.Marshal(v); err == nil {
		_ = json.Unmarshal(text, &out)
	}
	return out
}

func compare(name string, expected, actual []any) {
	Calls.Add(1)
	if !reflect.DeepEqual(expected, actual) {
		if Mismatches.Add(1) <= 10 {
			log.Printf("[rust-anything] mismatch in %s: expected %v, got %v", name, expected, actual)
		}
	}
}

// ErrInvalid is the original's sentinel error.
var ErrInvalid = orig.ErrInvalid

// ErrVersion is the original's sentinel error.
var ErrVersion = orig.ErrVersion

// ErrLimit is the original's sentinel error.
var ErrLimit = orig.ErrLimit

// ErrIO is the original's sentinel error.
var ErrIO = orig.ErrIO

// ErrChanged is the original's sentinel error.
var ErrChanged = orig.ErrChanged

// ErrDAVSettings is the original's sentinel error.
var ErrDAVSettings = orig.ErrDAVSettings

// ErrDAVResponse is the original's sentinel error.
var ErrDAVResponse = orig.ErrDAVResponse

// ErrDAVNetwork is the original's sentinel error.
var ErrDAVNetwork = orig.ErrDAVNetwork

func remapErr(err error) error {
	if err == nil {
		return nil
	}
	if err == port.ErrInvalid {
		return orig.ErrInvalid
	}
	if errors.Is(err, port.ErrInvalid) {
		msg := err.Error()
		text := port.ErrInvalid.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrInvalid, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrInvalid)
		}
		return orig.ErrInvalid
	}
	if err == port.ErrVersion {
		return orig.ErrVersion
	}
	if errors.Is(err, port.ErrVersion) {
		msg := err.Error()
		text := port.ErrVersion.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrVersion, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrVersion)
		}
		return orig.ErrVersion
	}
	if err == port.ErrLimit {
		return orig.ErrLimit
	}
	if errors.Is(err, port.ErrLimit) {
		msg := err.Error()
		text := port.ErrLimit.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrLimit, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrLimit)
		}
		return orig.ErrLimit
	}
	if err == port.ErrIO {
		return orig.ErrIO
	}
	if errors.Is(err, port.ErrIO) {
		msg := err.Error()
		text := port.ErrIO.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrIO, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrIO)
		}
		return orig.ErrIO
	}
	if err == port.ErrChanged {
		return orig.ErrChanged
	}
	if errors.Is(err, port.ErrChanged) {
		msg := err.Error()
		text := port.ErrChanged.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrChanged, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrChanged)
		}
		return orig.ErrChanged
	}
	if err == port.ErrDAVSettings {
		return orig.ErrDAVSettings
	}
	if errors.Is(err, port.ErrDAVSettings) {
		msg := err.Error()
		text := port.ErrDAVSettings.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrDAVSettings, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrDAVSettings)
		}
		return orig.ErrDAVSettings
	}
	if err == port.ErrDAVResponse {
		return orig.ErrDAVResponse
	}
	if errors.Is(err, port.ErrDAVResponse) {
		msg := err.Error()
		text := port.ErrDAVResponse.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrDAVResponse, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrDAVResponse)
		}
		return orig.ErrDAVResponse
	}
	if err == port.ErrDAVNetwork {
		return orig.ErrDAVNetwork
	}
	if errors.Is(err, port.ErrDAVNetwork) {
		msg := err.Error()
		text := port.ErrDAVNetwork.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrDAVNetwork, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrDAVNetwork)
		}
		return orig.ErrDAVNetwork
	}
	return err
}

type rustAnythingHeld struct{}

func (rustAnythingHeld) Write(p []byte) (int, error) { return len(p), nil }

func init() {
	if mode != "new" {
		port.RustAnythingStdout = rustAnythingHeld{}
	}
}

// WorkspaceArchive shadows the original `WorkspaceArchive`.
func WorkspaceArchive(raArg0 string, raArg1 string) (string, error) {
	if mode == "new" {
		n0, n1 := port.WorkspaceArchive(raArg0, raArg1)
		return n0, remapErr(n1)
	}
	o0, o1 := orig.WorkspaceArchive(raArg0, raArg1)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("WorkspaceArchive", []any{"no panic"}, []any{r})
				}
			}()
			n0, n1 := port.WorkspaceArchive(raArg0, raArg1)
			compare("WorkspaceArchive", []any{o0, errText(o1)}, []any{n0, errText(remapErr(n1))})
		}()
	}
	return o0, o1
}

func errText(err error) any {
	if err == nil {
		return nil
	}
	return err.Error()
}
