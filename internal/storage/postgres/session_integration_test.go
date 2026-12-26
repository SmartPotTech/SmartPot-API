//go:build integration

package postgres

import (
	"context"
	"strings"
	"testing"
	"time"

	"github.com/SmartPotTech/SmartPot-API-Go/internal/cache"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/security"
)

func TestIntegrationDurableSessionSurvivesCacheReset(t *testing.T) {
	pool := integrationPool(t)
	ctx := context.Background()
	userID := seedUser(t, pool)
	repo := NewSessionRepository(pool)

	svc := security.NewTokenService(strings.Repeat("x", 32), time.Hour)
	svc.UseSessionStore(cache.NewStore(nil))
	svc.UseSessionBacking(repo)

	tok1, err := svc.IssueContext(ctx, userID.Hex(), "h8@example.test", security.RoleUser)
	if err != nil {
		t.Fatalf("IssueContext tok1: %v", err)
	}
	if err := svc.RevokeContext(ctx, tok1.Value); err != nil {
		t.Fatalf("RevokeContext: %v", err)
	}
	// Simula reinicio de Valkey cambiando a una caché vacía.
	svc.UseSessionStore(cache.NewStore(nil))
	if _, err := svc.ParseContext(ctx, tok1.Value); err == nil {
		t.Fatal("revoked JTI must stay rejected against PostgreSQL after cache reset")
	}

	if err := svc.BumpUserVersionContext(ctx, userID.Hex()); err != nil {
		t.Fatalf("BumpUserVersionContext: %v", err)
	}
	tok2, err := svc.IssueContext(ctx, userID.Hex(), "h8@example.test", security.RoleUser)
	if err != nil {
		t.Fatalf("IssueContext tok2: %v", err)
	}
	svc.UseSessionStore(cache.NewStore(nil))
	claims, err := svc.ParseContext(ctx, tok2.Value)
	if err != nil || claims.Version != 1 {
		t.Fatalf("ver=1 token must stay valid after cache reset: err=%v ver=%d", err, claims.Version)
	}

	// Borrado de cuenta en users invalida el JWT sin tabla tombstone con PII.
	if _, err := pool.Exec(ctx, "DELETE FROM users WHERE id = $1", userID.Hex()); err != nil {
		t.Fatalf("delete user: %v", err)
	}
	svc.UseSessionStore(cache.NewStore(nil))
	if _, err := svc.ParseContext(ctx, tok2.Value); err == nil {
		t.Fatal("deleted account JWT must stay rejected against PostgreSQL after cache reset")
	}

	// Purga de JTI expirados.
	if err := repo.RevokeJTI(ctx, "expired-jti-integration-test", time.Now().UTC().Add(-time.Minute)); err != nil {
		t.Fatalf("RevokeJTI expired: %v", err)
	}
	removed, err := repo.DeleteExpiredRevoked(ctx, time.Now().UTC())
	if err != nil || removed < 1 {
		t.Fatalf("DeleteExpiredRevoked = %d, %v", removed, err)
	}
}
