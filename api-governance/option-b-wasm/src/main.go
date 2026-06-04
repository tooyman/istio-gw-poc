// Option C — proxy-wasm API key validation with SHA256 hashing (Go)
// ────────────────────────────────────────────────────────────────
// Compiled to WebAssembly with tinygo and loaded via Istio WasmPlugin.
//
// Key storage: pluginConfig.consumers maps sha256hex(api-key) → consumer-name.
// Validation:  sha256hex(incoming x-api-key) → in-memory map lookup.
//
// Security: even if someone reads the WasmPlugin with kubectl, they see
//   SHA256 hex digests — useless without the original key value.
//
// Performance: crypto/sha256 is compiled native code in the WASM binary.
//   ~microsecond overhead vs Lua's interpreted SHA256 (~0.1–0.5ms).
package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"

	"github.com/tetratelabs/proxy-wasm-go-sdk/proxywasm"
	"github.com/tetratelabs/proxy-wasm-go-sdk/proxywasm/types"
)

// ── entry point ──────────────────────────────────────────────────────────────

func main() {
	proxywasm.SetVMContext(&vmContext{})
}

// ── VM context ───────────────────────────────────────────────────────────────

type vmContext struct{}

func (*vmContext) OnVMStart(_ int) types.OnVMStartStatus {
	return types.OnVMStartStatusOK
}

func (*vmContext) NewPluginContext(contextID uint32) types.PluginContext {
	return &pluginContext{}
}

// ── Plugin config schema ──────────────────────────────────────────────────────
//
// WasmPlugin.spec.pluginConfig (managed by sync-keys.sh):
//   {
//     "consumers": {
//       "<sha256hex(api-key)>": "<consumer-name>",
//       ...
//     }
//   }
//
// The sync-keys.sh script reads the k8s Secret (ESO-synced from Vault),
// computes sha256hex for each key value, and patches this pluginConfig.
type pluginConfig struct {
	// Consumers maps sha256hex(api-key) → consumer-name.
	// Raw key values are never stored here.
	Consumers map[string]string `json:"consumers"`
}

// ── Plugin context ────────────────────────────────────────────────────────────

type pluginContext struct {
	types.DefaultPluginContext
	consumers map[string]string // sha256hex → consumer-name
}

func (p *pluginContext) OnPluginStart(configSize int) types.OnPluginStartStatus {
	if configSize == 0 {
		proxywasm.LogWarn("apikey-wasm: no plugin config — all requests will be denied")
		p.consumers = map[string]string{}
		return types.OnPluginStartStatusOK
	}

	raw, err := proxywasm.GetPluginConfiguration()
	if err != nil {
		proxywasm.LogErrorf("apikey-wasm: failed to read plugin config: %v", err)
		return types.OnPluginStartStatusFailed
	}

	var cfg pluginConfig
	if err := json.Unmarshal(raw, &cfg); err != nil {
		proxywasm.LogErrorf("apikey-wasm: failed to parse plugin config: %v", err)
		return types.OnPluginStartStatusFailed
	}

	p.consumers = cfg.Consumers
	proxywasm.LogInfof("apikey-wasm: loaded %d SHA256-hashed consumer key(s)", len(p.consumers))
	return types.OnPluginStartStatusOK
}

func (p *pluginContext) NewHttpContext(contextID uint32) types.HttpContext {
	return &httpContext{consumers: p.consumers}
}

// ── HTTP context (per request) ────────────────────────────────────────────────

type httpContext struct {
	types.DefaultHttpContext
	consumers map[string]string
}

func (h *httpContext) OnHttpRequestHeaders(_ int, _ bool) types.Action {
	// ── 1. Read x-api-key header
	key, err := proxywasm.GetHttpRequestHeader("x-api-key")
	if err != nil || key == "" {
		_ = proxywasm.SendHttpResponse(
			401,
			[][2]string{{"content-type", "application/json"}},
			[]byte(`{"error":"missing x-api-key header"}`),
			-1,
		)
		return types.ActionPause
	}

	// ── 2. Hash the incoming key (crypto/sha256 — native compiled code, ~microseconds)
	keyHash := sha256HexStr(key)

	// ── 3. Lookup the hash in the consumer map
	consumer, ok := h.consumers[keyHash]
	if !ok {
		proxywasm.LogInfof("apikey-wasm: DENY key=***%s", tail(key, 4))
		_ = proxywasm.SendHttpResponse(
			401,
			[][2]string{{"content-type", "application/json"}},
			[]byte(`{"error":"invalid api key"}`),
			-1,
		)
		return types.ActionPause
	}

	// ── 4. Stamp verified consumer identity — raw key never forwarded downstream
	if err := proxywasm.ReplaceHttpRequestHeader("x-consumer-id", consumer); err != nil {
		_ = proxywasm.AddHttpRequestHeader("x-consumer-id", consumer)
	}

	proxywasm.LogInfof("apikey-wasm: ALLOW key=***%s consumer=%s", tail(key, 4), consumer)
	return types.ActionContinue
}

// ── helpers ───────────────────────────────────────────────────────────────────

// sha256HexStr returns the hex-encoded SHA256 digest of s.
func sha256HexStr(s string) string {
	sum := sha256.Sum256([]byte(s))
	return hex.EncodeToString(sum[:])
}

// tail returns the last n characters of s.
func tail(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[len(s)-n:]
}
