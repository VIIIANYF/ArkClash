// Package config runs the Go original and the Rust port of `internal/config/` side by side. Generated
// by rust-anything: import it in place of github.com/VOD-Studio/ArkClash/core/internal/config. RUST_ANYTHING_MODE=old|shadow|new.
package config

import (
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"reflect"
	"strings"
	"sync/atomic"

	orig "github.com/VOD-Studio/ArkClash/core/internal/config"
	port "rust-anything.local/config_rs"
)

var mode = func() string {
	if os.Getenv("RUST_ANYTHING_UNIT_CONFIG") == "original" {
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

// PreviewProfileMeta is the original's type.
type PreviewProfileMeta = orig.PreviewProfileMeta

// ProfileScript is the original's type.
type ProfileScript = orig.ProfileScript

// ErrCustomTunUnsupported is the original's sentinel error.
var ErrCustomTunUnsupported = orig.ErrCustomTunUnsupported

// ErrPreviewCoreUnavailable is the original's sentinel error.
var ErrPreviewCoreUnavailable = orig.ErrPreviewCoreUnavailable

// ErrPreviewInvalidProfile is the original's sentinel error.
var ErrPreviewInvalidProfile = orig.ErrPreviewInvalidProfile

// ErrPreviewNotFound is the original's sentinel error.
var ErrPreviewNotFound = orig.ErrPreviewNotFound

// ErrPreviewInvalidYAML is the original's sentinel error.
var ErrPreviewInvalidYAML = orig.ErrPreviewInvalidYAML

// ErrPreviewCustomTun is the original's sentinel error.
var ErrPreviewCustomTun = orig.ErrPreviewCustomTun

// ErrPreviewTooLarge is the original's sentinel error.
var ErrPreviewTooLarge = orig.ErrPreviewTooLarge

// ErrPreviewBuildFailed is the original's sentinel error.
var ErrPreviewBuildFailed = orig.ErrPreviewBuildFailed

// ErrDNSInvalid is the original's sentinel error.
var ErrDNSInvalid = orig.ErrDNSInvalid

// ErrDNSConflict is the original's sentinel error.
var ErrDNSConflict = orig.ErrDNSConflict

// ErrDNSIO is the original's sentinel error.
var ErrDNSIO = orig.ErrDNSIO

// ErrDNSApply is the original's sentinel error.
var ErrDNSApply = orig.ErrDNSApply

// ErrDNSListen is the original's sentinel error.
var ErrDNSListen = orig.ErrDNSListen

// ErrDNSProxyServersRequired is the original's sentinel error.
var ErrDNSProxyServersRequired = orig.ErrDNSProxyServersRequired

// ErrLocalProxyInput is the original's sentinel error.
var ErrLocalProxyInput = orig.ErrLocalProxyInput

// ErrGeneralInvalid is the original's sentinel error.
var ErrGeneralInvalid = orig.ErrGeneralInvalid

// ErrGeneralConflict is the original's sentinel error.
var ErrGeneralConflict = orig.ErrGeneralConflict

// ErrGeneralIO is the original's sentinel error.
var ErrGeneralIO = orig.ErrGeneralIO

// ErrGeneralApply is the original's sentinel error.
var ErrGeneralApply = orig.ErrGeneralApply

// ErrGeneralPort is the original's sentinel error.
var ErrGeneralPort = orig.ErrGeneralPort

// ErrGeneralPanel is the original's sentinel error.
var ErrGeneralPanel = orig.ErrGeneralPanel

// ErrSettingsInvalid is the original's sentinel error.
var ErrSettingsInvalid = orig.ErrSettingsInvalid

// ErrSettingsConflict is the original's sentinel error.
var ErrSettingsConflict = orig.ErrSettingsConflict

// ErrSettingsIO is the original's sentinel error.
var ErrSettingsIO = orig.ErrSettingsIO

// ErrSettingsApply is the original's sentinel error.
var ErrSettingsApply = orig.ErrSettingsApply

// ErrSettingsListen is the original's sentinel error.
var ErrSettingsListen = orig.ErrSettingsListen

// ErrAddedRulesMatchTarget is the original's sentinel error.
var ErrAddedRulesMatchTarget = orig.ErrAddedRulesMatchTarget

// ErrRuleSetInput is the original's sentinel error.
var ErrRuleSetInput = orig.ErrRuleSetInput

// ErrRuleSetDownload is the original's sentinel error.
var ErrRuleSetDownload = orig.ErrRuleSetDownload

// ErrRuleSetInUse is the original's sentinel error.
var ErrRuleSetInUse = orig.ErrRuleSetInUse

// ErrScriptStore is the original's sentinel error.
var ErrScriptStore = orig.ErrScriptStore

// ErrScriptMissing is the original's sentinel error.
var ErrScriptMissing = orig.ErrScriptMissing

// ErrScriptConfig is the original's sentinel error.
var ErrScriptConfig = orig.ErrScriptConfig

// ErrScriptConflict is the original's sentinel error.
var ErrScriptConflict = orig.ErrScriptConflict

// ErrScriptApply is the original's sentinel error.
var ErrScriptApply = orig.ErrScriptApply

func remapErr(err error) error {
	if err == nil {
		return nil
	}
	if err == port.ErrCustomTunUnsupported {
		return orig.ErrCustomTunUnsupported
	}
	if errors.Is(err, port.ErrCustomTunUnsupported) {
		msg := err.Error()
		text := port.ErrCustomTunUnsupported.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrCustomTunUnsupported, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrCustomTunUnsupported)
		}
		return orig.ErrCustomTunUnsupported
	}
	if err == port.ErrPreviewCoreUnavailable {
		return orig.ErrPreviewCoreUnavailable
	}
	if errors.Is(err, port.ErrPreviewCoreUnavailable) {
		msg := err.Error()
		text := port.ErrPreviewCoreUnavailable.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrPreviewCoreUnavailable, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrPreviewCoreUnavailable)
		}
		return orig.ErrPreviewCoreUnavailable
	}
	if err == port.ErrPreviewInvalidProfile {
		return orig.ErrPreviewInvalidProfile
	}
	if errors.Is(err, port.ErrPreviewInvalidProfile) {
		msg := err.Error()
		text := port.ErrPreviewInvalidProfile.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrPreviewInvalidProfile, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrPreviewInvalidProfile)
		}
		return orig.ErrPreviewInvalidProfile
	}
	if err == port.ErrPreviewNotFound {
		return orig.ErrPreviewNotFound
	}
	if errors.Is(err, port.ErrPreviewNotFound) {
		msg := err.Error()
		text := port.ErrPreviewNotFound.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrPreviewNotFound, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrPreviewNotFound)
		}
		return orig.ErrPreviewNotFound
	}
	if err == port.ErrPreviewInvalidYAML {
		return orig.ErrPreviewInvalidYAML
	}
	if errors.Is(err, port.ErrPreviewInvalidYAML) {
		msg := err.Error()
		text := port.ErrPreviewInvalidYAML.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrPreviewInvalidYAML, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrPreviewInvalidYAML)
		}
		return orig.ErrPreviewInvalidYAML
	}
	if err == port.ErrPreviewCustomTun {
		return orig.ErrPreviewCustomTun
	}
	if errors.Is(err, port.ErrPreviewCustomTun) {
		msg := err.Error()
		text := port.ErrPreviewCustomTun.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrPreviewCustomTun, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrPreviewCustomTun)
		}
		return orig.ErrPreviewCustomTun
	}
	if err == port.ErrPreviewTooLarge {
		return orig.ErrPreviewTooLarge
	}
	if errors.Is(err, port.ErrPreviewTooLarge) {
		msg := err.Error()
		text := port.ErrPreviewTooLarge.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrPreviewTooLarge, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrPreviewTooLarge)
		}
		return orig.ErrPreviewTooLarge
	}
	if err == port.ErrPreviewBuildFailed {
		return orig.ErrPreviewBuildFailed
	}
	if errors.Is(err, port.ErrPreviewBuildFailed) {
		msg := err.Error()
		text := port.ErrPreviewBuildFailed.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrPreviewBuildFailed, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrPreviewBuildFailed)
		}
		return orig.ErrPreviewBuildFailed
	}
	if err == port.ErrDNSInvalid {
		return orig.ErrDNSInvalid
	}
	if errors.Is(err, port.ErrDNSInvalid) {
		msg := err.Error()
		text := port.ErrDNSInvalid.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrDNSInvalid, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrDNSInvalid)
		}
		return orig.ErrDNSInvalid
	}
	if err == port.ErrDNSConflict {
		return orig.ErrDNSConflict
	}
	if errors.Is(err, port.ErrDNSConflict) {
		msg := err.Error()
		text := port.ErrDNSConflict.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrDNSConflict, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrDNSConflict)
		}
		return orig.ErrDNSConflict
	}
	if err == port.ErrDNSIO {
		return orig.ErrDNSIO
	}
	if errors.Is(err, port.ErrDNSIO) {
		msg := err.Error()
		text := port.ErrDNSIO.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrDNSIO, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrDNSIO)
		}
		return orig.ErrDNSIO
	}
	if err == port.ErrDNSApply {
		return orig.ErrDNSApply
	}
	if errors.Is(err, port.ErrDNSApply) {
		msg := err.Error()
		text := port.ErrDNSApply.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrDNSApply, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrDNSApply)
		}
		return orig.ErrDNSApply
	}
	if err == port.ErrDNSListen {
		return orig.ErrDNSListen
	}
	if errors.Is(err, port.ErrDNSListen) {
		msg := err.Error()
		text := port.ErrDNSListen.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrDNSListen, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrDNSListen)
		}
		return orig.ErrDNSListen
	}
	if err == port.ErrDNSProxyServersRequired {
		return orig.ErrDNSProxyServersRequired
	}
	if errors.Is(err, port.ErrDNSProxyServersRequired) {
		msg := err.Error()
		text := port.ErrDNSProxyServersRequired.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrDNSProxyServersRequired, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrDNSProxyServersRequired)
		}
		return orig.ErrDNSProxyServersRequired
	}
	if err == port.ErrLocalProxyInput {
		return orig.ErrLocalProxyInput
	}
	if errors.Is(err, port.ErrLocalProxyInput) {
		msg := err.Error()
		text := port.ErrLocalProxyInput.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrLocalProxyInput, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrLocalProxyInput)
		}
		return orig.ErrLocalProxyInput
	}
	if err == port.ErrGeneralInvalid {
		return orig.ErrGeneralInvalid
	}
	if errors.Is(err, port.ErrGeneralInvalid) {
		msg := err.Error()
		text := port.ErrGeneralInvalid.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrGeneralInvalid, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrGeneralInvalid)
		}
		return orig.ErrGeneralInvalid
	}
	if err == port.ErrGeneralConflict {
		return orig.ErrGeneralConflict
	}
	if errors.Is(err, port.ErrGeneralConflict) {
		msg := err.Error()
		text := port.ErrGeneralConflict.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrGeneralConflict, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrGeneralConflict)
		}
		return orig.ErrGeneralConflict
	}
	if err == port.ErrGeneralIO {
		return orig.ErrGeneralIO
	}
	if errors.Is(err, port.ErrGeneralIO) {
		msg := err.Error()
		text := port.ErrGeneralIO.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrGeneralIO, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrGeneralIO)
		}
		return orig.ErrGeneralIO
	}
	if err == port.ErrGeneralApply {
		return orig.ErrGeneralApply
	}
	if errors.Is(err, port.ErrGeneralApply) {
		msg := err.Error()
		text := port.ErrGeneralApply.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrGeneralApply, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrGeneralApply)
		}
		return orig.ErrGeneralApply
	}
	if err == port.ErrGeneralPort {
		return orig.ErrGeneralPort
	}
	if errors.Is(err, port.ErrGeneralPort) {
		msg := err.Error()
		text := port.ErrGeneralPort.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrGeneralPort, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrGeneralPort)
		}
		return orig.ErrGeneralPort
	}
	if err == port.ErrGeneralPanel {
		return orig.ErrGeneralPanel
	}
	if errors.Is(err, port.ErrGeneralPanel) {
		msg := err.Error()
		text := port.ErrGeneralPanel.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrGeneralPanel, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrGeneralPanel)
		}
		return orig.ErrGeneralPanel
	}
	if err == port.ErrSettingsInvalid {
		return orig.ErrSettingsInvalid
	}
	if errors.Is(err, port.ErrSettingsInvalid) {
		msg := err.Error()
		text := port.ErrSettingsInvalid.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrSettingsInvalid, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrSettingsInvalid)
		}
		return orig.ErrSettingsInvalid
	}
	if err == port.ErrSettingsConflict {
		return orig.ErrSettingsConflict
	}
	if errors.Is(err, port.ErrSettingsConflict) {
		msg := err.Error()
		text := port.ErrSettingsConflict.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrSettingsConflict, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrSettingsConflict)
		}
		return orig.ErrSettingsConflict
	}
	if err == port.ErrSettingsIO {
		return orig.ErrSettingsIO
	}
	if errors.Is(err, port.ErrSettingsIO) {
		msg := err.Error()
		text := port.ErrSettingsIO.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrSettingsIO, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrSettingsIO)
		}
		return orig.ErrSettingsIO
	}
	if err == port.ErrSettingsApply {
		return orig.ErrSettingsApply
	}
	if errors.Is(err, port.ErrSettingsApply) {
		msg := err.Error()
		text := port.ErrSettingsApply.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrSettingsApply, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrSettingsApply)
		}
		return orig.ErrSettingsApply
	}
	if err == port.ErrSettingsListen {
		return orig.ErrSettingsListen
	}
	if errors.Is(err, port.ErrSettingsListen) {
		msg := err.Error()
		text := port.ErrSettingsListen.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrSettingsListen, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrSettingsListen)
		}
		return orig.ErrSettingsListen
	}
	if err == port.ErrAddedRulesMatchTarget {
		return orig.ErrAddedRulesMatchTarget
	}
	if errors.Is(err, port.ErrAddedRulesMatchTarget) {
		msg := err.Error()
		text := port.ErrAddedRulesMatchTarget.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrAddedRulesMatchTarget, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrAddedRulesMatchTarget)
		}
		return orig.ErrAddedRulesMatchTarget
	}
	if err == port.ErrRuleSetInput {
		return orig.ErrRuleSetInput
	}
	if errors.Is(err, port.ErrRuleSetInput) {
		msg := err.Error()
		text := port.ErrRuleSetInput.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrRuleSetInput, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrRuleSetInput)
		}
		return orig.ErrRuleSetInput
	}
	if err == port.ErrRuleSetDownload {
		return orig.ErrRuleSetDownload
	}
	if errors.Is(err, port.ErrRuleSetDownload) {
		msg := err.Error()
		text := port.ErrRuleSetDownload.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrRuleSetDownload, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrRuleSetDownload)
		}
		return orig.ErrRuleSetDownload
	}
	if err == port.ErrRuleSetInUse {
		return orig.ErrRuleSetInUse
	}
	if errors.Is(err, port.ErrRuleSetInUse) {
		msg := err.Error()
		text := port.ErrRuleSetInUse.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrRuleSetInUse, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrRuleSetInUse)
		}
		return orig.ErrRuleSetInUse
	}
	if err == port.ErrScriptStore {
		return orig.ErrScriptStore
	}
	if errors.Is(err, port.ErrScriptStore) {
		msg := err.Error()
		text := port.ErrScriptStore.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrScriptStore, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrScriptStore)
		}
		return orig.ErrScriptStore
	}
	if err == port.ErrScriptMissing {
		return orig.ErrScriptMissing
	}
	if errors.Is(err, port.ErrScriptMissing) {
		msg := err.Error()
		text := port.ErrScriptMissing.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrScriptMissing, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrScriptMissing)
		}
		return orig.ErrScriptMissing
	}
	if err == port.ErrScriptConfig {
		return orig.ErrScriptConfig
	}
	if errors.Is(err, port.ErrScriptConfig) {
		msg := err.Error()
		text := port.ErrScriptConfig.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrScriptConfig, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrScriptConfig)
		}
		return orig.ErrScriptConfig
	}
	if err == port.ErrScriptConflict {
		return orig.ErrScriptConflict
	}
	if errors.Is(err, port.ErrScriptConflict) {
		msg := err.Error()
		text := port.ErrScriptConflict.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrScriptConflict, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrScriptConflict)
		}
		return orig.ErrScriptConflict
	}
	if err == port.ErrScriptApply {
		return orig.ErrScriptApply
	}
	if errors.Is(err, port.ErrScriptApply) {
		msg := err.Error()
		text := port.ErrScriptApply.Error()
		if prefix := text + ": "; strings.HasPrefix(msg, prefix) {
			return fmt.Errorf("%w: %s", orig.ErrScriptApply, strings.TrimPrefix(msg, prefix))
		}
		if suffix := ": " + text; strings.HasSuffix(msg, suffix) {
			return fmt.Errorf("%s: %w", strings.TrimSuffix(msg, suffix), orig.ErrScriptApply)
		}
		return orig.ErrScriptApply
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

// HasSystemDNS shadows the original `HasSystemDNS`.
func HasSystemDNS(raArg0 []string) bool {
	if mode == "new" {
		n0 := port.HasSystemDNS(raArg0)
		return n0
	}
	o0 := orig.HasSystemDNS(raArg0)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("HasSystemDNS", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.HasSystemDNS(raArg0)
			compare("HasSystemDNS", []any{o0}, []any{n0})
		}()
	}
	return o0
}

// DNSOverridesPath shadows the original `DNSOverridesPath`.
func DNSOverridesPath(raArg0 string) string {
	if mode == "new" {
		n0 := port.DNSOverridesPath(raArg0)
		return n0
	}
	o0 := orig.DNSOverridesPath(raArg0)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("DNSOverridesPath", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.DNSOverridesPath(raArg0)
			compare("DNSOverridesPath", []any{o0}, []any{n0})
		}()
	}
	return o0
}

// ValidProxyFilterExpression shadows the original `ValidProxyFilterExpression`.
func ValidProxyFilterExpression(raArg0 string) bool {
	if mode == "new" {
		n0 := port.ValidProxyFilterExpression(raArg0)
		return n0
	}
	o0 := orig.ValidProxyFilterExpression(raArg0)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("ValidProxyFilterExpression", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.ValidProxyFilterExpression(raArg0)
			compare("ValidProxyFilterExpression", []any{o0}, []any{n0})
		}()
	}
	return o0
}

// InvalidProxyFilterPart shadows the original `InvalidProxyFilterPart`.
func InvalidProxyFilterPart(raArg0 string) int {
	if mode == "new" {
		n0 := port.InvalidProxyFilterPart(raArg0)
		return n0
	}
	o0 := orig.InvalidProxyFilterPart(raArg0)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("InvalidProxyFilterPart", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.InvalidProxyFilterPart(raArg0)
			compare("InvalidProxyFilterPart", []any{o0}, []any{n0})
		}()
	}
	return o0
}

// GeneralSettingsPath shadows the original `GeneralSettingsPath`.
func GeneralSettingsPath(raArg0 string) string {
	if mode == "new" {
		n0 := port.GeneralSettingsPath(raArg0)
		return n0
	}
	o0 := orig.GeneralSettingsPath(raArg0)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("GeneralSettingsPath", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.GeneralSettingsPath(raArg0)
			compare("GeneralSettingsPath", []any{o0}, []any{n0})
		}()
	}
	return o0
}

// ValidProfileID shadows the original `ValidProfileID`.
func ValidProfileID(raArg0 string) bool {
	if mode == "new" {
		n0 := port.ValidProfileID(raArg0)
		return n0
	}
	o0 := orig.ValidProfileID(raArg0)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("ValidProfileID", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.ValidProfileID(raArg0)
			compare("ValidProfileID", []any{o0}, []any{n0})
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

// ReadProfileTypes shadows the original `ReadProfileTypes`.
func ReadProfileTypes(raArg0 string) (map[string]string, error) {
	if mode == "new" {
		n0, n1 := port.ReadProfileTypes(raArg0)
		return n0, remapErr(n1)
	}
	o0, o1 := orig.ReadProfileTypes(raArg0)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("ReadProfileTypes", []any{"no panic"}, []any{r})
				}
			}()
			n0, n1 := port.ReadProfileTypes(raArg0)
			compare("ReadProfileTypes", []any{o0, errText(o1)}, []any{n0, errText(remapErr(n1))})
		}()
	}
	return o0, o1
}

// ReadPreviewProfileMeta shadows the original `ReadPreviewProfileMeta`.
func ReadPreviewProfileMeta(raArg0 string, raArg1 string) (PreviewProfileMeta, error) {
	if mode == "new" {
		n0, n1 := port.ReadPreviewProfileMeta(raArg0, raArg1)
		return convert[PreviewProfileMeta](n0), remapErr(n1)
	}
	o0, o1 := orig.ReadPreviewProfileMeta(raArg0, raArg1)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("ReadPreviewProfileMeta", []any{"no panic"}, []any{r})
				}
			}()
			n0, n1 := port.ReadPreviewProfileMeta(raArg0, raArg1)
			compare("ReadPreviewProfileMeta", []any{o0, errText(o1)}, []any{convert[PreviewProfileMeta](n0), errText(remapErr(n1))})
		}()
	}
	return o0, o1
}

// BuiltinRuleTarget shadows the original `BuiltinRuleTarget`.
func BuiltinRuleTarget(raArg0 string) bool {
	if mode == "new" {
		n0 := port.BuiltinRuleTarget(raArg0)
		return n0
	}
	o0 := orig.BuiltinRuleTarget(raArg0)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("BuiltinRuleTarget", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.BuiltinRuleTarget(raArg0)
			compare("BuiltinRuleTarget", []any{o0}, []any{n0})
		}()
	}
	return o0
}

// ValidRuleTargetName shadows the original `ValidRuleTargetName`.
func ValidRuleTargetName(raArg0 string) bool {
	if mode == "new" {
		n0 := port.ValidRuleTargetName(raArg0)
		return n0
	}
	o0 := orig.ValidRuleTargetName(raArg0)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("ValidRuleTargetName", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.ValidRuleTargetName(raArg0)
			compare("ValidRuleTargetName", []any{o0}, []any{n0})
		}()
	}
	return o0
}

// ValidExitName shadows the original `ValidExitName`.
func ValidExitName(raArg0 string) bool {
	if mode == "new" {
		n0 := port.ValidExitName(raArg0)
		return n0
	}
	o0 := orig.ValidExitName(raArg0)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("ValidExitName", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.ValidExitName(raArg0)
			compare("ValidExitName", []any{o0}, []any{n0})
		}()
	}
	return o0
}

// AddedRulesPath shadows the original `AddedRulesPath`.
func AddedRulesPath(raArg0 string) string {
	if mode == "new" {
		n0 := port.AddedRulesPath(raArg0)
		return n0
	}
	o0 := orig.AddedRulesPath(raArg0)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("AddedRulesPath", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.AddedRulesPath(raArg0)
			compare("AddedRulesPath", []any{o0}, []any{n0})
		}()
	}
	return o0
}

// ValidRuleSetRevision shadows the original `ValidRuleSetRevision`.
func ValidRuleSetRevision(raArg0 string) bool {
	if mode == "new" {
		n0 := port.ValidRuleSetRevision(raArg0)
		return n0
	}
	o0 := orig.ValidRuleSetRevision(raArg0)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("ValidRuleSetRevision", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.ValidRuleSetRevision(raArg0)
			compare("ValidRuleSetRevision", []any{o0}, []any{n0})
		}()
	}
	return o0
}

// RuleSetCatalogPath shadows the original `RuleSetCatalogPath`.
func RuleSetCatalogPath(raArg0 string) string {
	if mode == "new" {
		n0 := port.RuleSetCatalogPath(raArg0)
		return n0
	}
	o0 := orig.RuleSetCatalogPath(raArg0)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("RuleSetCatalogPath", []any{"no panic"}, []any{r})
				}
			}()
			n0 := port.RuleSetCatalogPath(raArg0)
			compare("RuleSetCatalogPath", []any{o0}, []any{n0})
		}()
	}
	return o0
}

// ReadProfileScript shadows the original `ReadProfileScript`.
func ReadProfileScript(raArg0 string, raArg1 string) (ProfileScript, error) {
	if mode == "new" {
		n0, n1 := port.ReadProfileScript(raArg0, raArg1)
		return convert[ProfileScript](n0), remapErr(n1)
	}
	o0, o1 := orig.ReadProfileScript(raArg0, raArg1)
	if mode != "old" {
		func() {
			defer func() {
				if r := recover(); r != nil {
					compare("ReadProfileScript", []any{"no panic"}, []any{r})
				}
			}()
			n0, n1 := port.ReadProfileScript(raArg0, raArg1)
			compare("ReadProfileScript", []any{o0, errText(o1)}, []any{convert[ProfileScript](n0), errText(remapErr(n1))})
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
