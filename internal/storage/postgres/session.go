package postgres

import (
	"context"
	"errors"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// SessionRepository implementa security.SessionBackingStore sobre PostgreSQL
// (users.session_version y tabla revoked_jwt_tokens) para persistir revocaciones (H8).
type SessionRepository struct {
	pool *pgxpool.Pool
}

// NewSessionRepository crea el adaptador durable de estado de sesión JWT.
func NewSessionRepository(pool *pgxpool.Pool) *SessionRepository {
	return &SessionRepository{pool: pool}
}

// CheckSession consulta en un solo viaje la versión de sesión del usuario y si el JTI fue revocado.
func (r *SessionRepository) CheckSession(ctx context.Context, userID, jti string) (int, bool, bool, error) {
	oid, err := parseOID(userID)
	if err != nil {
		return 0, false, false, nil
	}
	var (
		ver     *int
		revoked bool
	)
	err = r.pool.QueryRow(ctx,
		"SELECT (SELECT session_version FROM users WHERE id = $1), "+
			"CASE WHEN $2 = '' THEN false ELSE EXISTS(SELECT 1 FROM revoked_jwt_tokens WHERE jti = $2 AND expires_at > now()) END",
		oid.Hex(), jti).Scan(&ver, &revoked)
	if err != nil {
		return 0, false, false, err
	}
	if ver == nil {
		return 0, false, revoked, nil
	}
	return *ver, true, revoked, nil
}

// SessionVersion devuelve la versión de sesión persistida para emitir tokens consistentes tras reinicio de caché.
func (r *SessionRepository) SessionVersion(ctx context.Context, userID string) (int, bool, error) {
	oid, err := parseOID(userID)
	if err != nil {
		return 0, false, nil
	}
	var ver int
	err = r.pool.QueryRow(ctx, "SELECT session_version FROM users WHERE id = $1", oid.Hex()).Scan(&ver)
	if errors.Is(err, pgx.ErrNoRows) {
		return 0, false, nil
	}
	if err != nil {
		return 0, false, err
	}
	return ver, true, nil
}

// BumpSessionVersion incrementa de forma atómica users.session_version al cambiar o restablecer contraseña.
func (r *SessionRepository) BumpSessionVersion(ctx context.Context, userID string) (int, error) {
	oid, err := parseOID(userID)
	if err != nil {
		return 0, errors.New("invalid user id")
	}
	var ver int
	err = r.pool.QueryRow(ctx,
		"UPDATE users SET session_version = session_version + 1 WHERE id = $1 RETURNING session_version",
		oid.Hex()).Scan(&ver)
	if errors.Is(err, pgx.ErrNoRows) {
		return 0, errors.New("account does not exist")
	}
	return ver, err
}

// RevokeJTI persiste la revocación del JTI hasta su expiración natural de forma idempotente.
func (r *SessionRepository) RevokeJTI(ctx context.Context, jti string, expiresAt time.Time) error {
	_, err := r.pool.Exec(ctx,
		"INSERT INTO revoked_jwt_tokens (jti, expires_at) VALUES ($1, $2) "+
			"ON CONFLICT (jti) DO UPDATE SET expires_at = GREATEST(revoked_jwt_tokens.expires_at, EXCLUDED.expires_at)",
		jti, expiresAt.UTC())
	return err
}

// DeleteExpiredRevoked elimina las revocaciones cuyo JWT ya venció naturalmente.
func (r *SessionRepository) DeleteExpiredRevoked(ctx context.Context, now time.Time) (int64, error) {
	tag, err := r.pool.Exec(ctx, "DELETE FROM revoked_jwt_tokens WHERE expires_at <= $1", now)
	return tag.RowsAffected(), err
}
