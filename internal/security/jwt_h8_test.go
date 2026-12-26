package security

import (
	"context"
	"errors"
	"sync"
	"testing"
	"time"

	"github.com/SmartPotTech/SmartPot-API-Go/internal/cache"
)

// resettableCache envuelve cache.Cache para simular reinicios o desalojos completos de Valkey sin carreras.
type resettableCache struct {
	mu    sync.RWMutex
	inner cache.Cache
}

func newResettableCache() *resettableCache {
	return &resettableCache{inner: cache.NewStore(nil)}
}

func (c *resettableCache) Wipe() {
	c.mu.Lock()
	c.inner = cache.NewStore(nil)
	c.mu.Unlock()
}

func (c *resettableCache) Get(key string) (string, bool) {
	c.mu.RLock()
	in := c.inner
	c.mu.RUnlock()
	return in.Get(key)
}

func (c *resettableCache) Put(key, value string, ttl time.Duration) {
	c.mu.RLock()
	in := c.inner
	c.mu.RUnlock()
	in.Put(key, value, ttl)
}

func (c *resettableCache) SetIfAbsent(key string, ttl time.Duration) bool {
	c.mu.RLock()
	in := c.inner
	c.mu.RUnlock()
	return in.SetIfAbsent(key, ttl)
}

func (c *resettableCache) Take(key string) (string, bool) {
	c.mu.RLock()
	in := c.inner
	c.mu.RUnlock()
	return in.Take(key)
}

func (c *resettableCache) Delete(keys ...string) {
	c.mu.RLock()
	in := c.inner
	c.mu.RUnlock()
	in.Delete(keys...)
}

func (c *resettableCache) Increment(key string, ttl time.Duration) int64 {
	c.mu.RLock()
	in := c.inner
	c.mu.RUnlock()
	return in.Increment(key, ttl)
}

func (c *resettableCache) Available() bool { return true }

// memSessionBacking emula el respaldo durable en PostgreSQL para pruebas deterministas de H8.
type memSessionBacking struct {
	mu          sync.Mutex
	users       map[string]int
	revoked     map[string]time.Time
	failErr     error
	onCheckHook func()
}

func newMemSessionBacking(userIDs ...string) *memSessionBacking {
	u := make(map[string]int, len(userIDs))
	for _, id := range userIDs {
		u[id] = 0
	}
	return &memSessionBacking{users: u, revoked: map[string]time.Time{}}
}

func (b *memSessionBacking) DeleteUser(userID string) {
	b.mu.Lock()
	delete(b.users, userID)
	b.mu.Unlock()
}

func (b *memSessionBacking) SetError(err error) {
	b.mu.Lock()
	b.failErr = err
	b.mu.Unlock()
}

func (b *memSessionBacking) CheckSession(_ context.Context, userID, jti string) (int, bool, bool, error) {
	b.mu.Lock()
	hook := b.onCheckHook
	b.onCheckHook = nil
	if b.failErr != nil {
		err := b.failErr
		b.mu.Unlock()
		return 0, false, false, err
	}
	ver, exists := b.users[userID]
	exp, isRevoked := b.revoked[jti]
	revoked := isRevoked && exp.After(time.Now())
	b.mu.Unlock()

	if hook != nil {
		hook()
	}
	return ver, exists, revoked, nil
}

func (b *memSessionBacking) SessionVersion(_ context.Context, userID string) (int, bool, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.failErr != nil {
		return 0, false, b.failErr
	}
	ver, exists := b.users[userID]
	return ver, exists, nil
}

func (b *memSessionBacking) BumpSessionVersion(_ context.Context, userID string) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.failErr != nil {
		return 0, b.failErr
	}
	ver, exists := b.users[userID]
	if !exists {
		return 0, errors.New("user not found")
	}
	ver++
	b.users[userID] = ver
	return ver, nil
}

func (b *memSessionBacking) RevokeJTI(_ context.Context, jti string, expiresAt time.Time) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.failErr != nil {
		return b.failErr
	}
	b.revoked[jti] = expiresAt
	return nil
}

func TestH8RevokedJwtSurvivesValkeyRestart(t *testing.T) {
	const userID = "6718f0a1b2c3d4e5f6a7b8c9"
	ctx := context.Background()
	valkey := newResettableCache()
	backing := newMemSessionBacking(userID)

	svc := NewTokenService(testSecret, time.Hour)
	svc.UseSessionStore(valkey)
	svc.UseSessionBacking(backing)

	tok, err := svc.IssueContext(ctx, userID, "a@b.com", RoleUser)
	if err != nil {
		t.Fatalf("IssueContext: %v", err)
	}
	if err := svc.RevokeContext(ctx, tok.Value); err != nil {
		t.Fatalf("RevokeContext: %v", err)
	}

	// Simula reinicio completo o eviction de Valkey.
	valkey.Wipe()

	if _, err := svc.ParseContext(ctx, tok.Value); err == nil {
		t.Fatal("H8-A: revoked JWT must stay rejected after Valkey restart")
	}
}

func TestH8BumpedVersionSurvivesValkeyRestartWithoutFalseLockout(t *testing.T) {
	const userID = "6718f0a1b2c3d4e5f6a7b8c9"
	ctx := context.Background()
	valkey := newResettableCache()
	backing := newMemSessionBacking(userID)

	svc := NewTokenService(testSecret, time.Hour)
	svc.UseSessionStore(valkey)
	svc.UseSessionBacking(backing)

	oldTok, err := svc.IssueContext(ctx, userID, "a@b.com", RoleUser)
	if err != nil {
		t.Fatalf("issue old: %v", err)
	}
	if err := svc.BumpUserVersionContext(ctx, userID); err != nil {
		t.Fatalf("bump: %v", err)
	}
	newTok, err := svc.IssueContext(ctx, userID, "a@b.com", RoleUser)
	if err != nil {
		t.Fatalf("issue new: %v", err)
	}

	// Reinicio de Valkey: el JWT viejo (ver=0) no debe revivir y el válido (ver=1) no debe bloquearse.
	valkey.Wipe()

	if _, err := svc.ParseContext(ctx, oldTok.Value); err == nil {
		t.Fatal("H8-A: bumped ver=0 JWT must stay rejected after Valkey restart")
	}
	claims, err := svc.ParseContext(ctx, newTok.Value)
	if err != nil {
		t.Fatalf("H8-B: valid ver=1 JWT must NOT be rejected after Valkey restart: %v", err)
	}
	if claims.Version != 1 {
		t.Fatalf("claims.Version = %d, want 1", claims.Version)
	}

	// Un login posterior al reinicio también debe emitir ver=1 (nunca 0).
	valkey.Wipe()
	afterRestart, err := svc.IssueContext(ctx, userID, "a@b.com", RoleUser)
	if err != nil {
		t.Fatalf("issue after restart: %v", err)
	}
	parsed, err := svc.ParseContext(ctx, afterRestart.Value)
	if err != nil || parsed.Version != 1 {
		t.Fatalf("token issued after Valkey restart must carry ver=1 and parse cleanly: err=%v ver=%d", err, parsed.Version)
	}
}

func TestH8DeletedAccountJwtRejectedAfterValkeyRestart(t *testing.T) {
	const userID = "6718f0a1b2c3d4e5f6a7b8c9"
	ctx := context.Background()
	valkey := newResettableCache()
	backing := newMemSessionBacking(userID)

	svc := NewTokenService(testSecret, time.Hour)
	svc.UseSessionStore(valkey)
	svc.UseSessionBacking(backing)

	tok, err := svc.IssueContext(ctx, userID, "a@b.com", RoleUser)
	if err != nil {
		t.Fatalf("issue: %v", err)
	}
	svc.ForgetUser(userID)
	backing.DeleteUser(userID)

	valkey.Wipe()

	if _, err := svc.ParseContext(ctx, tok.Value); err == nil {
		t.Fatal("H8-A: deleted user's JWT must stay rejected after Valkey restart")
	}
}

func TestH8BackingStoreFailureFailsClosed(t *testing.T) {
	const userID = "6718f0a1b2c3d4e5f6a7b8c9"
	ctx := context.Background()
	valkey := newResettableCache()
	backing := newMemSessionBacking(userID)

	svc := NewTokenService(testSecret, time.Hour)
	svc.UseSessionStore(valkey)
	svc.UseSessionBacking(backing)

	tok, err := svc.IssueContext(ctx, userID, "a@b.com", RoleUser)
	if err != nil {
		t.Fatalf("issue: %v", err)
	}
	valkey.Wipe()
	backing.SetError(errors.New("postgres unavailable"))

	if _, err := svc.ParseContext(ctx, tok.Value); err == nil {
		t.Fatal("H8 fail-closed: ParseContext must reject when durable backing store returns an error")
	}
	if _, err := svc.IssueContext(ctx, userID, "a@b.com", RoleUser); err == nil {
		t.Fatal("H8 fail-closed: IssueContext must fail when durable backing store returns an error")
	}
}

func TestH8ConcurrentReadThroughAndBumpNeverDowngradesCache(t *testing.T) {
	const userID = "6718f0a1b2c3d4e5f6a7b8c9"
	ctx := context.Background()
	valkey := newResettableCache()
	backing := newMemSessionBacking(userID)

	svc := NewTokenService(testSecret, time.Hour)
	svc.UseSessionStore(valkey)
	svc.UseSessionBacking(backing)

	oldTok, err := svc.IssueContext(ctx, userID, "a@b.com", RoleUser)
	if err != nil {
		t.Fatalf("issue: %v", err)
	}
	valkey.Wipe()

	// Mientras ParseContext lee ver=0 de PostgreSQL, BumpUserVersionContext sube a ver=1 y avanza la barrera.
	backing.mu.Lock()
	backing.onCheckHook = func() {
		if err := svc.BumpUserVersionContext(ctx, userID); err != nil {
			t.Errorf("concurrent bump failed: %v", err)
		}
	}
	backing.mu.Unlock()

	_, _ = svc.ParseContext(ctx, oldTok.Value)

	// La caché no debe haber retrocedido a "0": la siguiente lectura debe seguir rechazando oldTok.
	if raw, ok := valkey.Get(userVersionKey + userID); ok && raw == "0" {
		t.Fatalf("stale cache repopulation regressed %s back to 0", userVersionKey+userID)
	}
	if _, err := svc.ParseContext(ctx, oldTok.Value); err == nil {
		t.Fatal("old ver=0 JWT must be rejected after concurrent bump")
	}
}
