package security

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"strconv"
	"time"

	"github.com/SmartPotTech/SmartPot-API-Go/internal/cache"
	"github.com/golang-jwt/jwt/v5"
)

// SessionBackingStore respalda de forma durable la versión de sesión y los JTI revocados en PostgreSQL
// para que reinicios o desalojos de Valkey nunca revivan JWTs ni bloqueen sesiones válidas (H8).
type SessionBackingStore interface {
	// CheckSession consulta la versión vigente del usuario y si el JTI figura revocado.
	// Si la cuenta ya fue eliminada devuelve exists = false.
	CheckSession(ctx context.Context, userID, jti string) (version int, exists bool, revoked bool, err error)
	// SessionVersion devuelve la versión durable de sesión de la cuenta (exists = false si fue eliminada).
	SessionVersion(ctx context.Context, userID string) (version int, exists bool, err error)
	// BumpSessionVersion incrementa atómicamente la versión durable de sesión y devuelve el nuevo valor.
	BumpSessionVersion(ctx context.Context, userID string) (int, error)
	// RevokeJTI persiste la revocación del JTI hasta su expiración natural.
	RevokeJTI(ctx context.Context, jti string, expiresAt time.Time) error
}

const (
	// JWTIssuer identifica los tokens de la API; se valida al parsear.
	JWTIssuer  = "smartpot-api"
	roleClaim  = "role"
	emailClaim = "email"
	jtiClaim   = "jti"
	verClaim   = "ver"

	revokedKey        = "jwt:revoked:"
	userVersionKey    = "jwt:user-version:"
	userVersionGenKey = "jwt:user-gen:"
	sessionVersionTTL = 8 * 24 * time.Hour
	backingTimeout    = 5 * time.Second

	// SessionCookieName es la cookie HttpOnly que transporta el JWT de la sesión.
	SessionCookieName = "smartpot_session"
	// CSRFCookieName es la cookie de doble envío vinculada al JWT de la sesión.
	CSRFCookieName = "smartpot_csrf"
	// CSRFHeaderName es la cabecera que debe coincidir con CSRFCookieName en peticiones de escritura.
	CSRFHeaderName = "X-CSRF-Token"
)

// deletedUserVersion marca cuentas eliminadas para seguir rechazando sus tokens en caché.
const (
	deletedUserVersion = -1
	deletedUserValue   = "-1"
)

// TokenService emite y valida tokens JWT HS256. Usa el mismo secreto, issuer y
// claims que la versión en Java, por lo que los tokens son interoperables.
type TokenService struct {
	secret     []byte
	expiration time.Duration
	now        func() time.Time
	// connections, si existe, permite que el guard acepte tokens de conexión.
	connections ConnectionAuthenticator
	// sessions, si existe, acelera en Valkey los rechazos por logout, cambio de clave y borrado.
	sessions cache.Cache
	// backing, si existe, respalda en PostgreSQL versiones de sesión y JTI revocados (H8).
	backing SessionBackingStore
}

// NewTokenService crea el servicio con el secreto y la vigencia del token.
func NewTokenService(secret string, expiration time.Duration) *TokenService {
	return &TokenService{secret: []byte(secret), expiration: expiration, now: time.Now}
}

// IssuedToken es el token firmado y su fecha de expiración.
type IssuedToken struct {
	Value     string
	ExpiresAt time.Time
}

// UseSessionStore habilita el almacenamiento en caché de sesiones con Valkey.
func (s *TokenService) UseSessionStore(store cache.Cache) {
	s.sessions = store
}

// UseSessionBacking conecta el respaldo durable en PostgreSQL para sesiones JWT (H8).
func (s *TokenService) UseSessionBacking(backing SessionBackingStore) {
	s.backing = backing
}

// Issue firma un token para el usuario con un jti único y la versión de sesión vigente.
func (s *TokenService) Issue(userID, email, role string) (IssuedToken, error) {
	ctx, cancel := context.WithTimeout(context.Background(), backingTimeout)
	defer cancel()
	return s.IssueContext(ctx, userID, email, role)
}

// IssueContext firma un token leyendo la versión durable desde PostgreSQL cuando está configurada
// para no emitir ver=0 tras un reinicio de Valkey (H8).
func (s *TokenService) IssueContext(ctx context.Context, userID, email, role string) (IssuedToken, error) {
	ver, err := s.resolveVersionForIssue(ctx, userID)
	if err != nil {
		return IssuedToken{}, err
	}
	now := s.now().UTC().Truncate(time.Second)
	exp := now.Add(s.expiration)
	jti, err := randomHex(16)
	if err != nil {
		return IssuedToken{}, err
	}
	claims := jwt.MapClaims{
		"iss":      JWTIssuer,
		"sub":      userID,
		"iat":      now.Unix(),
		"exp":      exp.Unix(),
		jtiClaim:   jti,
		verClaim:   ver,
		emailClaim: email,
		roleClaim:  role,
	}
	signed, err := jwt.NewWithClaims(jwt.SigningMethodHS256, claims).SignedString(s.secret)
	if err != nil {
		return IssuedToken{}, err
	}
	return IssuedToken{Value: signed, ExpiresAt: exp}, nil
}

// CSRFToken deriva el token CSRF vinculado con HMAC-SHA256 al JWT de la sesión.
func (s *TokenService) CSRFToken(sessionToken string) string {
	mac := hmac.New(sha256.New, s.secret)
	mac.Write([]byte("csrf:"))
	mac.Write([]byte(sessionToken))
	sum := mac.Sum(nil)
	return hex.EncodeToString(sum[:16])
}

// Claims son los datos que la API lee del token.
type Claims struct {
	UserID    string
	Email     string
	Role      string
	JTI       string
	Version   int
	IssuedAt  time.Time
	ExpiresAt time.Time
}

// Parse valida la firma, el algoritmo (HS256), el issuer, la expiración y el estado de sesión.
func (s *TokenService) Parse(tokenString string) (Claims, error) {
	ctx, cancel := context.WithTimeout(context.Background(), backingTimeout)
	defer cancel()
	return s.ParseContext(ctx, tokenString)
}

// ParseContext valida criptografía, caché rápida de rechazos y respaldo durable fail-closed (H8).
func (s *TokenService) ParseContext(ctx context.Context, tokenString string) (Claims, error) {
	parsed, err := s.parseClaimsOnly(tokenString)
	if err != nil {
		return Claims{}, err
	}

	// Ruta rápida en Valkey: rechaza de inmediato tokens ya sabidos revocados, obsoletos o borrados.
	if s.sessions != nil {
		if parsed.JTI != "" {
			if _, revoked := s.sessions.Get(revokedKey + parsed.JTI); revoked {
				return Claims{}, errors.New("token revoked")
			}
		}
		if raw, ok := s.sessions.Get(userVersionKey + parsed.UserID); ok {
			if raw == deletedUserValue {
				return Claims{}, errors.New("token version is no longer valid")
			}
			if cachedVer, convErr := strconv.Atoi(raw); convErr == nil {
				if parsed.Version < cachedVer {
					return Claims{}, errors.New("token version is no longer valid")
				}
				if s.backing == nil && parsed.Version != cachedVer {
					return Claims{}, errors.New("token version is no longer valid")
				}
			}
		} else if s.backing == nil && parsed.Version != 0 {
			return Claims{}, errors.New("token version is no longer valid")
		}
	}

	// Respaldo durable fail-closed: protege contra reinicio o desalojo selectivo en Valkey (H8).
	if s.backing != nil {
		genBefore := s.versionGeneration(parsed.UserID)
		dbVer, exists, revoked, checkErr := s.backing.CheckSession(ctx, parsed.UserID, parsed.JTI)
		if checkErr != nil {
			return Claims{}, errors.New("could not verify session state")
		}
		effectiveVer := deletedUserVersion
		if exists {
			effectiveVer = dbVer
		}
		if s.sessions != nil {
			if revoked && parsed.JTI != "" {
				if ttl := parsed.ExpiresAt.Sub(s.now()); ttl > 0 {
					s.sessions.Put(revokedKey+parsed.JTI, "1", ttl)
				}
			}
			// Solo se repuebla Valkey si ninguna rotación o borrado avanzó la barrera durante la consulta.
			if s.versionGeneration(parsed.UserID) == genBefore {
				s.sessions.Put(userVersionKey+parsed.UserID, strconv.Itoa(effectiveVer), s.versionCacheTTL())
			}
		}
		if revoked {
			return Claims{}, errors.New("token revoked")
		}
		if !exists || parsed.Version != dbVer {
			return Claims{}, errors.New("token version is no longer valid")
		}
	}

	return parsed, nil
}

// Revoke invalida el token presentado hasta su expiración natural (logout).
func (s *TokenService) Revoke(tokenString string) {
	ctx, cancel := context.WithTimeout(context.Background(), backingTimeout)
	defer cancel()
	_ = s.RevokeContext(ctx, tokenString)
}

// RevokeContext persiste la revocación del JTI en PostgreSQL (si está configurado) y en Valkey.
func (s *TokenService) RevokeContext(ctx context.Context, tokenString string) error {
	if (s.sessions == nil && s.backing == nil) || tokenString == "" {
		return nil
	}
	claims, err := s.parseClaimsOnly(tokenString)
	if err != nil || claims.JTI == "" {
		return nil
	}
	ttl := claims.ExpiresAt.Sub(s.now())
	if ttl <= 0 {
		return nil
	}
	if s.backing != nil {
		if err := s.backing.RevokeJTI(ctx, claims.JTI, claims.ExpiresAt); err != nil {
			return err
		}
	}
	if s.sessions != nil {
		s.sessions.Put(revokedKey+claims.JTI, "1", ttl)
	}
	return nil
}

// BumpUserVersion invalida todos los tokens emitidos para el usuario (cambio o reset de contraseña).
func (s *TokenService) BumpUserVersion(userID string) {
	ctx, cancel := context.WithTimeout(context.Background(), backingTimeout)
	defer cancel()
	_ = s.BumpUserVersionContext(ctx, userID)
}

// BumpUserVersionContext incrementa atómicamente users.session_version y avanza la barrera de caché (H8).
func (s *TokenService) BumpUserVersionContext(ctx context.Context, userID string) error {
	if userID == "" || (s.sessions == nil && s.backing == nil) {
		return nil
	}
	ttl := s.versionCacheTTL()
	var next int
	if s.backing != nil {
		var err error
		next, err = s.backing.BumpSessionVersion(ctx, userID)
		if err != nil {
			return err
		}
	} else {
		next = s.userVersion(userID) + 1
	}
	if s.sessions != nil {
		s.sessions.Increment(userVersionGenKey+userID, ttl)
		s.sessions.Put(userVersionKey+userID, strconv.Itoa(next), ttl)
	}
	return nil
}

// ForgetUser marca como eliminada la versión de sesión en caché para rechazar JWT al instante;
// la ausencia de la fila en users respalda el rechazo de forma durable si Valkey se reinicia (H8).
func (s *TokenService) ForgetUser(userID string) {
	if s.sessions == nil || userID == "" {
		return
	}
	ttl := s.versionCacheTTL()
	s.sessions.Increment(userVersionGenKey+userID, ttl)
	s.sessions.Put(userVersionKey+userID, deletedUserValue, ttl)
}

func (s *TokenService) parseClaimsOnly(tokenString string) (Claims, error) {
	parsed, err := jwt.Parse(tokenString, func(*jwt.Token) (any, error) {
		return s.secret, nil
	},
		jwt.WithValidMethods([]string{"HS256"}),
		jwt.WithIssuer(JWTIssuer),
		jwt.WithExpirationRequired(),
	)
	if err != nil || !parsed.Valid {
		return Claims{}, errors.New("invalid token")
	}
	claims, ok := parsed.Claims.(jwt.MapClaims)
	if !ok {
		return Claims{}, errors.New("invalid token")
	}
	sub, _ := claims["sub"].(string)
	if sub == "" {
		return Claims{}, errors.New("token without subject")
	}
	email, _ := claims[emailClaim].(string)
	role, _ := claims[roleClaim].(string)
	jti, _ := claims[jtiClaim].(string)
	version := 0
	if raw, ok := claims[verClaim].(float64); ok {
		version = int(raw)
	}
	var iatTime, expTime time.Time
	if iat, err := claims.GetIssuedAt(); err == nil && iat != nil {
		iatTime = iat.UTC()
	}
	if exp, err := claims.GetExpirationTime(); err == nil && exp != nil {
		expTime = exp.UTC()
	}
	return Claims{
		UserID:    sub,
		Email:     email,
		Role:      role,
		JTI:       jti,
		Version:   version,
		IssuedAt:  iatTime,
		ExpiresAt: expTime,
	}, nil
}

func (s *TokenService) resolveVersionForIssue(ctx context.Context, userID string) (int, error) {
	if s.backing == nil {
		return s.userVersion(userID), nil
	}
	genBefore := s.versionGeneration(userID)
	ver, exists, err := s.backing.SessionVersion(ctx, userID)
	if err != nil {
		return 0, err
	}
	if !exists {
		return 0, errors.New("account does not exist")
	}
	if s.sessions != nil && s.versionGeneration(userID) == genBefore {
		s.sessions.Put(userVersionKey+userID, strconv.Itoa(ver), s.versionCacheTTL())
	}
	return ver, nil
}

func (s *TokenService) versionCacheTTL() time.Duration {
	ttl := s.expiration + time.Hour
	if ttl < sessionVersionTTL {
		ttl = sessionVersionTTL
	}
	return ttl
}

func (s *TokenService) versionGeneration(userID string) string {
	if s.sessions == nil || userID == "" {
		return ""
	}
	gen, _ := s.sessions.Get(userVersionGenKey + userID)
	return gen
}

func (s *TokenService) userVersion(userID string) int {
	if s.sessions == nil || userID == "" {
		return 0
	}
	raw, ok := s.sessions.Get(userVersionKey + userID)
	if !ok {
		return 0
	}
	if raw == deletedUserValue {
		return deletedUserVersion
	}
	version, err := strconv.Atoi(raw)
	if err != nil {
		return 0
	}
	return version
}

func randomHex(size int) (string, error) {
	buf := make([]byte, size)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	return hex.EncodeToString(buf), nil
}
