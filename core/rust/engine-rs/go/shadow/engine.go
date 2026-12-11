// Package engine runs the Go original and the Rust port of `internal/engine/` side by side. Generated
// by rust-anything: import it in place of github.com/VOD-Studio/ArkClash/core/internal/engine. RUST_ANYTHING_MODE=old|shadow|new.
package engine

import (
	"encoding/json"
	"log"
	"os"
	"reflect"
	"sync/atomic"

	orig "github.com/VOD-Studio/ArkClash/core/internal/engine"
	port "rust-anything.local/engine_rs"
)

var mode = func() string {
	if os.Getenv("RUST_ANYTHING_UNIT_ENGINE") == "original" {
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

type rustAnythingHeld struct{}

func (rustAnythingHeld) Write(p []byte) (int, error) { return len(p), nil }

func init() {
	if mode != "new" {
		port.RustAnythingStdout = rustAnythingHeld{}
	}
}

// SelectionPath shadows the original `SelectionPath`.
func SelectionPath(raArg0 string, raArg1 string) string {
	if mode == "new" {
		n0 := port.SelectionPath(raArg0, raArg1)
		return n0
	}
	o0 := orig.SelectionPath(raArg0, raArg1)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("SelectionPath", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.SelectionPath(raArg0, raArg1)
			compare("SelectionPath", []any{o0}, []any{n0})
		}()
	}
	return o0
}

// ReadSelections shadows the original `ReadSelections`.
func ReadSelections(raArg0 string, raArg1 string) (map[string]string, error) {
	if mode == "new" {
		n0, n1 := port.ReadSelections(raArg0, raArg1)
		return n0, n1
	}
	o0, o1 := orig.ReadSelections(raArg0, raArg1)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("ReadSelections", []any{"no panic"}, []any{r})
				}
			}()
			n0, n1 := port.ReadSelections(raArg0, raArg1)
			compare("ReadSelections", []any{o0, errText(o1)}, []any{n0, errText(n1)})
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
