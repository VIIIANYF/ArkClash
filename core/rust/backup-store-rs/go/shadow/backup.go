// Package backup runs the Go original and the Rust port of `internal/backup/store.go` side by side. Generated
// by rust-anything: import it in place of github.com/VOD-Studio/ArkClash/core/internal/backup. RUST_ANYTHING_MODE=old|shadow|new.
package backup

import (
	"encoding/json"
	"log"
	"os"
	"reflect"
	"sync/atomic"

	orig "github.com/VOD-Studio/ArkClash/core/internal/backup"
	port "rust-anything.local/backup_store_rs"
)

var mode = func() string {
	if os.Getenv("RUST_ANYTHING_UNIT_BACKUP_STORE") == "original" {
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

type rustAnythingHeld struct{}

func (rustAnythingHeld) Write(p []byte) (int, error) { return len(p), nil }

func init() {
	if mode != "new" {
		port.RustAnythingStdout = rustAnythingHeld{}
	}
}

// Generation shadows the original `Generation`.
func Generation(raArg0 string) string {
	if mode == "new" {
		n0 := port.Generation(raArg0)
		return n0
	}
	o0 := orig.Generation(raArg0)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("Generation", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.Generation(raArg0)
			compare("Generation", []any{o0}, []any{n0})
		}()
	}
	return o0
}

// InStore shadows the original `InStore`.
func InStore(raArg0 string) bool {
	if mode == "new" {
		n0 := port.InStore(raArg0)
		return n0
	}
	o0 := orig.InStore(raArg0)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("InStore", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.InStore(raArg0)
			compare("InStore", []any{o0}, []any{n0})
		}()
	}
	return o0
}

// DataPath shadows the original `DataPath`.
func DataPath(raArg0 string, raArg1 string) string {
	if mode == "new" {
		n0 := port.DataPath(raArg0, raArg1)
		return n0
	}
	o0 := orig.DataPath(raArg0, raArg1)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("DataPath", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.DataPath(raArg0, raArg1)
			compare("DataPath", []any{o0}, []any{n0})
		}()
	}
	return o0
}

func errText(err error) any {
	if err == nil {
		return nil
	}
	return err.Error()
}
