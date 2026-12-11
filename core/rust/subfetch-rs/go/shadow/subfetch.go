// Package subfetch runs the Go original and the Rust port of `internal/subfetch/` side by side. Generated
// by rust-anything: import it in place of github.com/VOD-Studio/ArkClash/core/internal/subfetch. RUST_ANYTHING_MODE=old|shadow|new.
package subfetch

import (
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"reflect"
	"strings"
	"sync/atomic"

	orig "github.com/VOD-Studio/ArkClash/core/internal/subfetch"
	port "rust-anything.local/subfetch_rs"
)

var mode = func() string {
	if os.Getenv("RUST_ANYTHING_UNIT_SUBFETCH") == "original" {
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

// ErrAgeRequired is the original's sentinel error.
var ErrAgeRequired = orig.ErrAgeRequired

// ErrAgeDecrypt is the original's sentinel error.
var ErrAgeDecrypt = orig.ErrAgeDecrypt

func remapErr(err error) error {
	if err == nil {
		return nil
	}
	if err == port.ErrAgeRequired {
		return orig.ErrAgeRequired
	}
	if errors.Is(err, port.ErrAgeRequired) {
		msg := err.Error()
		text := port.ErrAgeRequired.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrAgeRequired, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrAgeRequired)
		}
		return orig.ErrAgeRequired
	}
	if err == port.ErrAgeDecrypt {
		return orig.ErrAgeDecrypt
	}
	if errors.Is(err, port.ErrAgeDecrypt) {
		msg := err.Error()
		text := port.ErrAgeDecrypt.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrAgeDecrypt, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrAgeDecrypt)
		}
		return orig.ErrAgeDecrypt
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

// DefaultUserAgent shadows the original `DefaultUserAgent`.
func DefaultUserAgent() string {
	if mode == "new" {
		n0 := port.DefaultUserAgent()
		return n0
	}
	o0 := orig.DefaultUserAgent()
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("DefaultUserAgent", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.DefaultUserAgent()
			compare("DefaultUserAgent", []any{o0}, []any{n0})
		}()
	}
	return o0
}

// CheckProfilePath shadows the original `CheckProfilePath`.
func CheckProfilePath(raArg0 string, raArg1 string) error {
	if mode == "new" {
		n0 := port.CheckProfilePath(raArg0, raArg1)
		return remapErr(n0)
	}
	o0 := orig.CheckProfilePath(raArg0, raArg1)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("CheckProfilePath", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.CheckProfilePath(raArg0, raArg1)
			compare("CheckProfilePath", []any{errText(o0)}, []any{errText(remapErr(n0))})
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
