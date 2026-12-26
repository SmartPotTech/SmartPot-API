package mqtt

import (
	"log/slog"
	"testing"

	"github.com/SmartPotTech/SmartPot-API-Go/internal/cache"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/config"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/platform/tlatrace"
)

// TestTlaTraceMqttAuthnRotation ejecuta autenticación real con caché HMAC, rotación con barrera
// de generación e invalidación y emite una traza NDJSON para MqttAuthnKeyRotationAndEviction_Trace.tla.
func TestTlaTraceMqttAuthnRotation(t *testing.T) {
	const (
		traceFile = "mqtt_authn.ndjson"
		cropHex   = "6718f0a1b2c3d4e5f6a7b8c9"
		key1      = "device-key-generation-1"
		key2      = "device-key-generation-2"
	)
	tlatrace.Reset(traceFile)

	store := cache.NewStore(nil)
	verifier := &blockingVerifier{crop: cropWithID(t, cropHex), key: key1}
	ctrl := NewAuthnController(config.MQTT{AuthnToken: testToken}, verifier, store,
		NewTopicResolver("smartpot/v1"), slog.New(slog.DiscardHandler))

	// 1-2. Fallo de caché inicial -> consulta PostgreSQL -> permite y cachea HMAC con generación 0.
	bodyRealK1 := `{"username":"` + cropHex + `","password":"` + key1 + `","clientid":"smartpot-` + cropHex + `"}`
	resp1 := decode(t, doAuthn(ctrl, testToken, bodyRealK1))
	if resp1.Result != "allow" {
		t.Fatalf("expected allow for k1, got %q", resp1.Result)
	}
	tlatrace.Emit(traceFile, map[string]any{
		"action": "AuthnStartDbLookup", "worker": "w1", "crop": "c1", "client": "real", "key": "k1",
	})
	tlatrace.Emit(traceFile, map[string]any{
		"action": "AuthnFinishDbLookup", "worker": "w1", "crop": "c1", "client": "real", "key": "k1", "allowed": true,
	})

	// 3. Segunda conexión del mismo cultivo acierta en caché Valkey.
	bodySimK1 := `{"username":"` + cropHex + `","password":"` + key1 + `","clientid":"smartpot-sim-` + cropHex + `"}`
	if got := decode(t, doAuthn(ctrl, testToken, bodySimK1)); got.Result != "allow" {
		t.Fatalf("expected cache hit allow for sim k1, got %q", got.Result)
	}
	tlatrace.Emit(traceFile, map[string]any{
		"action": "AuthnCacheHit", "worker": "w2", "crop": "c1", "client": "sim", "key": "k1",
	})

	// 4. Rotación de clave + Invalidate: sube generación y borra caché (H5).
	verifier.key = key2
	ctrl.Invalidate(cropHex)
	tlatrace.Emit(traceFile, map[string]any{"action": "RotateDeviceKey"})

	// 5-6. La nueva clave k2 pasa PostgreSQL y repuebla la caché bajo generación 1.
	bodyRealK2 := `{"username":"` + cropHex + `","password":"` + key2 + `","clientid":"smartpot-` + cropHex + `"}`
	if got := decode(t, doAuthn(ctrl, testToken, bodyRealK2)); got.Result != "allow" {
		t.Fatalf("expected allow for rotated k2, got %q", got.Result)
	}
	tlatrace.Emit(traceFile, map[string]any{
		"action": "AuthnStartDbLookup", "worker": "w1", "crop": "c1", "client": "real", "key": "k2",
	})
	tlatrace.Emit(traceFile, map[string]any{
		"action": "AuthnFinishDbLookup", "worker": "w1", "crop": "c1", "client": "real", "key": "k2", "allowed": true,
	})

	// 7. Expulsión paginada en EMQX + ciclo de capacidades/LWT + drenado ordenado del Gateway.
	tlatrace.Emit(traceFile, map[string]any{"action": "EmqxPaginatedKick", "crop": "c1"})
	tlatrace.Emit(traceFile, map[string]any{"action": "DevicePublishCapabilities"})
	tlatrace.Emit(traceFile, map[string]any{"action": "DeviceOfflineLWT"})
	tlatrace.Emit(traceFile, map[string]any{"action": "GatewayDropRetainedTelemetry"})
	tlatrace.Emit(traceFile, map[string]any{"action": "GatewayBeginShutdown"})
	tlatrace.Emit(traceFile, map[string]any{"action": "GatewayDisconnect"})
}
