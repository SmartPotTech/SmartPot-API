package security

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/SmartPotTech/SmartPot-API-Go/internal/platform/tlatrace"
)

// TestTlaTraceAuthSessionLifecycle ejercita emisión, logout, reinicios de Valkey, rotación de
// versión (H8) y borrado durable en TokenService, emitiendo traza NDJSON para AuthSessionMcpAndQuotas_Trace.tla.
func TestTlaTraceAuthSessionLifecycle(t *testing.T) {
	const (
		traceFile = "auth_session_api.ndjson"
		userID    = "6718f0a1b2c3d4e5f6a7b8c9"
	)
	tlatrace.Reset(traceFile)

	ctx := context.Background()
	valkey := newResettableCache()
	backing := newMemSessionBacking(userID)
	tokens := NewTokenService(testSecret, time.Hour)
	tokens.UseSessionStore(valkey)
	tokens.UseSessionBacking(backing)

	// 1-2. Emisión y validación de JWT 1 (ver=0).
	tok1, err := tokens.IssueContext(ctx, userID, "user@example.test", RoleUser)
	if err != nil {
		t.Fatalf("issue tok1: %v", err)
	}
	tlatrace.Emit(traceFile, map[string]any{
		"mode": "SESSION_RESET", "action": "IssueJwt", "user": "u1", "jti": 1,
	})
	if _, err := tokens.ParseContext(ctx, tok1.Value); err != nil {
		t.Fatalf("tok1 must be valid: %v", err)
	}
	tlatrace.Emit(traceFile, map[string]any{
		"mode": "SESSION_RESET", "action": "ValidateJwt", "user": "u1", "jti": 1, "expectedValid": true,
	})

	// 3-5. Logout revoca JWT 1 de forma durable; tras reinicio de Valkey sigue rechazándose (H8-A).
	if err := tokens.RevokeContext(ctx, tok1.Value); err != nil {
		t.Fatalf("revoke tok1: %v", err)
	}
	tlatrace.Emit(traceFile, map[string]any{
		"mode": "SESSION_RESET", "action": "LogoutRevokeJwt", "jti": 1,
	})
	valkey.Wipe()
	tlatrace.Emit(traceFile, map[string]any{
		"mode": "SESSION_RESET", "action": "ValkeyRestartOrEvict",
	})
	if _, err := tokens.ParseContext(ctx, tok1.Value); err == nil {
		t.Fatal("revoked tok1 must stay rejected after Valkey restart")
	}
	tlatrace.Emit(traceFile, map[string]any{
		"mode": "SESSION_RESET", "action": "ValidateJwt", "user": "u1", "jti": 1, "expectedValid": false,
	})

	// 6-9. Cambio de clave sube session_version a 1, emite JWT 2 (ver=1) y sobrevive reinicio de Valkey (H8-B).
	if err := tokens.BumpUserVersionContext(ctx, userID); err != nil {
		t.Fatalf("bump version: %v", err)
	}
	tlatrace.Emit(traceFile, map[string]any{
		"mode": "SESSION_RESET", "action": "ChangePasswordBump", "user": "u1",
	})
	tok2, err := tokens.IssueContext(ctx, userID, "user@example.test", RoleUser)
	if err != nil {
		t.Fatalf("issue tok2: %v", err)
	}
	tlatrace.Emit(traceFile, map[string]any{
		"mode": "SESSION_RESET", "action": "IssueJwt", "user": "u1", "jti": 2,
	})
	valkey.Wipe()
	tlatrace.Emit(traceFile, map[string]any{
		"mode": "SESSION_RESET", "action": "ValkeyRestartOrEvict",
	})
	if claims, err := tokens.ParseContext(ctx, tok2.Value); err != nil || claims.Version != 1 {
		t.Fatalf("valid ver=1 tok2 must remain valid after Valkey restart: err=%v ver=%d", err, claims.Version)
	}
	tlatrace.Emit(traceFile, map[string]any{
		"mode": "SESSION_RESET", "action": "ValidateJwt", "user": "u1", "jti": 2, "expectedValid": true,
	})

	// 10-12. Caída transitoria de PostgreSQL fuerza rechazo fail-closed hasta su recuperación (H8).
	backing.SetError(errors.New("postgres unavailable"))
	tlatrace.Emit(traceFile, map[string]any{
		"mode": "SESSION_RESET", "action": "ToggleDbOutage",
	})
	if _, err := tokens.ParseContext(ctx, tok2.Value); err == nil {
		t.Fatal("ParseContext must fail closed when backing store is unavailable")
	}
	tlatrace.Emit(traceFile, map[string]any{
		"mode": "SESSION_RESET", "action": "ValidateJwt", "user": "u1", "jti": 2, "expectedValid": false,
	})
	backing.SetError(nil)
	tlatrace.Emit(traceFile, map[string]any{
		"mode": "SESSION_RESET", "action": "ToggleDbOutage",
	})

	// 13-15. Borrado de cuenta persiste el rechazo incluso tras reiniciar Valkey (H8-A).
	tokens.ForgetUser(userID)
	backing.DeleteUser(userID)
	tlatrace.Emit(traceFile, map[string]any{
		"mode": "SESSION_RESET", "action": "DeleteAccount", "user": "u1",
	})
	valkey.Wipe()
	tlatrace.Emit(traceFile, map[string]any{
		"mode": "SESSION_RESET", "action": "ValkeyRestartOrEvict",
	})
	if _, err := tokens.ParseContext(ctx, tok2.Value); err == nil {
		t.Fatal("deleted account tok2 must stay rejected after Valkey restart")
	}
	tlatrace.Emit(traceFile, map[string]any{
		"mode": "SESSION_RESET", "action": "ValidateJwt", "user": "u1", "jti": 2, "expectedValid": false,
	})
}
