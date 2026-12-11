// Package diagnostics runs the Go original and the Rust port of `internal/diagnostics/` side by side. Generated
// by rust-anything: import it in place of github.com/VOD-Studio/ArkClash/core/internal/diagnostics. RUST_ANYTHING_MODE=old|shadow|new.
package diagnostics

import (
	"encoding/json"
	"log"
	"os"
	"reflect"
	"sync/atomic"

	orig "github.com/VOD-Studio/ArkClash/core/internal/diagnostics"
	port "rust-anything.local/diagnostics_rs"
)

var mode = func() string {
	if os.Getenv("RUST_ANYTHING_UNIT_DIAGNOSTICS") == "original" {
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

// LogText is the original's type.
type LogText = orig.LogText

// ErrLogsDisabled is the original's sentinel error.
var ErrLogsDisabled = orig.ErrLogsDisabled

type rustAnythingHeld struct{}

func (rustAnythingHeld) Write(p []byte) (int, error) { return len(p), nil }

func init() {
	if mode != "new" {
		port.RustAnythingStdout = rustAnythingHeld{}
	}
}

// TruncateLogUTF8 shadows the original `TruncateLogUTF8`.
func TruncateLogUTF8(raArg0 string, raArg1 int) string {
	if mode == "new" {
		n0 := port.TruncateLogUTF8(raArg0, raArg1)
		return n0
	}
	o0 := orig.TruncateLogUTF8(raArg0, raArg1)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("TruncateLogUTF8", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.TruncateLogUTF8(raArg0, raArg1)
			compare("TruncateLogUTF8", []any{o0}, []any{n0})
		}()
	}
	return o0
}

// PlainLogText shadows the original `PlainLogText`.
func PlainLogText(raArg0 string, raArg1 int) string {
	if mode == "new" {
		n0 := port.PlainLogText(raArg0, raArg1)
		return n0
	}
	o0 := orig.PlainLogText(raArg0, raArg1)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("PlainLogText", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.PlainLogText(raArg0, raArg1)
			compare("PlainLogText", []any{o0}, []any{n0})
		}()
	}
	return o0
}

// SanitizeEventField shadows the original `SanitizeEventField`.
func SanitizeEventField(raArg0 string, raArg1 string, raArg2 int) string {
	if mode == "new" {
		n0 := port.SanitizeEventField(raArg0, raArg1, raArg2)
		return n0
	}
	o0 := orig.SanitizeEventField(raArg0, raArg1, raArg2)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("SanitizeEventField", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.SanitizeEventField(raArg0, raArg1, raArg2)
			compare("SanitizeEventField", []any{o0}, []any{n0})
		}()
	}
	return o0
}

// SanitizeLogText shadows the original `SanitizeLogText`.
func SanitizeLogText(raArg0 string) string {
	if mode == "new" {
		n0 := port.SanitizeLogText(raArg0)
		return n0
	}
	o0 := orig.SanitizeLogText(raArg0)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("SanitizeLogText", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.SanitizeLogText(raArg0)
			compare("SanitizeLogText", []any{o0}, []any{n0})
		}()
	}
	return o0
}

// SanitizeDNSUpstream shadows the original `SanitizeDNSUpstream`.
func SanitizeDNSUpstream(raArg0 string) string {
	if mode == "new" {
		n0 := port.SanitizeDNSUpstream(raArg0)
		return n0
	}
	o0 := orig.SanitizeDNSUpstream(raArg0)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("SanitizeDNSUpstream", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.SanitizeDNSUpstream(raArg0)
			compare("SanitizeDNSUpstream", []any{o0}, []any{n0})
		}()
	}
	return o0
}

// DescribeLogText shadows the original `DescribeLogText`.
func DescribeLogText(raArg0 string, raArg1 string, raArg2 string, raArg3 bool) LogText {
	if mode == "new" {
		n0 := port.DescribeLogText(raArg0, raArg1, raArg2, raArg3)
		return convert[LogText](n0)
	}
	o0 := orig.DescribeLogText(raArg0, raArg1, raArg2, raArg3)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("DescribeLogText", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.DescribeLogText(raArg0, raArg1, raArg2, raArg3)
			compare("DescribeLogText", []any{o0}, []any{convert[LogText](n0)})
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
