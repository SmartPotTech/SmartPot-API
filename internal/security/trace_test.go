package security

import (
	"testing"
	"time"

	"github.com/SmartPotTech/SmartPot-API-Go/internal/cache"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/platform/tlatrace"
)

// TestTlaTraceAuthSessionLifecycle ejercita emisión, revocación, rotación de versión y borrado de
// sesión en TokenService y emite traza NDJSON para AuthSessionMcpAndQuotas_Trace.tla.
func TestTlaTraceAuthSessionLifecycle(t *testing.T) {
	const (
		traceFile = "auth_session_api.ndjson"
		userID    = "6718f0a1b2c3d4e5f6a7b8c9"
	)
	tlatrace.Reset(traceFile)

	store := cache.NewStore(nil)
	tokens := NewTokenService(testSecret, time.Hour)
	tokens.UseSessionStore(store)

	// 1-2. Emisión y validación de JWT 1 (ver=0).
	tok1, err := tokens.Issue(userID, "user@example.test", RoleUser)
	if err != nil {
		t.Fatalf("issue tok1: %v", err)
	}
	tlatrace.Emit(traceFile, map[string]any{
		"mode": "SESSION_RESET", "action": "IssueJwt", "user": "u1", "jti": 1,
	})
	if _, err := tokens.Parse(tok1.Value); err != nil {
		t.Fatalf("tok1 must be valid: %v", err)
	}
	tlatrace.Emit(traceFile, map[string]any{
		"mode": "SESSION_RESET", "action": "ValidateJwt", "user": "u1", "jti": 1, "expectedValid": true,
	})

	// 3-4. Logout revoca JWT 1 y la validación lo rechaza.
	tokens.Revoke(tok1.Value)
	tlatrace.Emit(traceFile, map[string]any{
		"mode": "SESSION_RESET", "action": "LogoutRevokeJwt", "jti": 1,
	})
	if _, err := tokens.Parse(tok1.Value); err == nil {
		t.Fatal("revoked tok1 must be rejected")
	}
	tlatrace.Emit(traceFile, map[string]any{
		"mode": "SESSION_RESET", "action": "ValidateJwt", "user": "u1", "jti": 1, "expectedValid": false,
	})

	// 5-7. Emisión de JWT 2, cambio de contraseña (BumpUserVersion) y rechazo de versión obsoleta.
	tok2, err := tokens.Issue(userID, "user@example.test", RoleUser)
	if err != nil {
		t.Fatalf("issue tok2: %v", err)
	}
	tlatrace.Emit(traceFile, map[string]any{
		"mode": "SESSION_RESET", "action": "IssueJwt", "user": "u1", "jti": 2,
	})
	tokens.BumpUserVersion(userID)
	tlatrace.Emit(traceFile, map[string]any{
		"mode": "SESSION_RESET", "action": "ChangePasswordBump", "user": "u1",
	})
	if _, err := tokens.Parse(tok2.Value); err == nil {
		t.Fatal("bumped tok2 must be rejected")
	}
	tlatrace.Emit(traceFile, map[string]any{
		"mode": "SESSION_RESET", "action": "ValidateJwt", "user": "u1", "jti": 2, "expectedValid": false,
	})

	// 8. Borrado de cuenta invalida todas las sesiones.
	tokens.ForgetUser(userID)
	tlatrace.Emit(traceFile, map[string]any{
		"mode": "SESSION_RESET", "action": "DeleteAccount", "user": "u1",
	})
}
