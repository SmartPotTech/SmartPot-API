package ai

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/SmartPotTech/SmartPot-API-Go/internal/cache"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/config"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/platform/apperr"
	smartpotv1 "github.com/SmartPotTech/SmartPot-API-Go/internal/proto/v1"
	"google.golang.org/grpc"
	"google.golang.org/grpc/connectivity"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/status"
)

const (
	unavailableMsg = "The AI assistant is not available at this moment"
	disabledMsg    = "The AI assistant is disabled on this server"
	profilesTTL    = time.Hour
	// El estado del aprendizaje cambia rápido al recuperarse el Trainer; 60 s en
	// Valkey más 60 s en el navegador dejaban la API en enabled:false hasta 2 min.
	learningTTL      = 10 * time.Second
	staleCacheSuffix = ":stale"
	minStaleTTL      = 15 * time.Minute
	// La salud positiva se cachea poco y la negativa menos aún: no se puede
	// reportar ai:DOWN durante 26 s después de que la IA ya se recuperó.
	healthUpTTL     = 10 * time.Second
	healthDownTTL   = 2 * time.Second
	grpcCallTimeout = 1500 * time.Millisecond
	grpcDownPeriod  = 30 * time.Second
)

// Client es el cliente HTTP y gRPC del servicio interno de IA con Circuit Breaker, Retry exponencial y Singleflight.
type Client struct {
	enabled bool
	baseURL string
	token   string
	timeout time.Duration
	http    *http.Client
	// learningHTTP da al lote de aprendizaje un presupuesto mayor que el proxy
	// de la IA hacia el Trainer (10 s), para no abortar un guardado exitoso (H-11).
	learningHTTP *http.Client
	cache        cache.Cache
	clock        func() time.Time

	cb *CircuitBreaker
	sf *Singleflight

	grpcConn      *grpc.ClientConn
	grpcClient    smartpotv1.SmartPotAIServiceClient
	grpcTimeout   time.Duration
	grpcDownUntil atomic.Int64
	lastFallback  atomic.Int64

	mu              sync.Mutex
	healthCheckedAt time.Time
	healthy         bool
}

// defaultSocket es donde la IA abre su socket gRPC cuando comparten el volumen /var/run/smartpot.
const defaultSocket = "/var/run/smartpot/ai.sock"

// NewClient crea el cliente del servicio de IA. Usa gRPC (HTTP/2) por socket UNIX o TCP interno cuando está
// configurado y, ante cualquier fallo, REST por HTTP/1.1, que pasa por cualquier proxy.
func NewClient(cfg config.AI, store cache.Cache, clock func() time.Time) *Client {
	grpcTimeout := grpcCallTimeout
	if cfg.Timeout > 0 && cfg.Timeout < grpcTimeout {
		grpcTimeout = cfg.Timeout
	}
	c := &Client{
		enabled:      cfg.Enabled,
		baseURL:      strings.TrimRight(cfg.BaseURL, "/"),
		token:        cfg.Token,
		timeout:      cfg.Timeout,
		http:         &http.Client{Timeout: cfg.Timeout},
		learningHTTP: &http.Client{Timeout: cfg.Timeout + 6*time.Second},
		cache:        store,
		clock:        clock,
		grpcTimeout:  grpcTimeout,
		cb:           NewCircuitBreaker(5, 10*time.Second, clock),
		sf:           NewSingleflight(),
	}
	if !cfg.Enabled {
		return c
	}
	target := grpcTarget(cfg)
	if target == "" {
		return c
	}
	conn, err := grpc.NewClient(target, grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		slog.Warn("could not initialize gRPC client for AI; using REST", "target", target, "err", err)
		return c
	}
	c.grpcConn = conn
	c.grpcClient = smartpotv1.NewSmartPotAIServiceClient(conn)
	slog.Info("gRPC client for AI initialized", "target", target)
	return c
}

// grpcTarget elige el destino gRPC: socket configurado, dirección TCP configurada o el socket compartido si existe.
func grpcTarget(cfg config.AI) string {
	switch {
	case cfg.GRPCSocket != "":
		return "unix://" + cfg.GRPCSocket
	case cfg.GRPCAddr != "":
		return cfg.GRPCAddr
	}
	if _, err := os.Stat(defaultSocket); err == nil {
		return "unix://" + defaultSocket
	}
	return ""
}

// Close libera las conexiones gRPC activas.
func (c *Client) Close() error {
	if c.grpcConn != nil {
		return c.grpcConn.Close()
	}
	return nil
}

// IsEnabled indica si el asistente está habilitado.
func (c *Client) IsEnabled() bool { return c.enabled }

// CircuitState devuelve el estado actual del Circuit Breaker (CLOSED, HALF-OPEN, OPEN).
func (c *Client) CircuitState() CircuitState {
	if c.cb == nil {
		return StateClosed
	}
	return c.cb.State()
}

// Insights evalúa un cultivo: gRPC si está disponible y, si falla, REST con el
// mismo JSON. Toda la operación (gRPC + respaldo REST) pasa por el breaker, así
// que un éxito por cualquiera de los dos transportes lo cierra.
func (c *Client) Insights(ctx context.Context, req InsightRequest) (*InsightResponse, error) {
	if err := c.requireEnabled(); err != nil {
		return nil, err
	}
	var resp InsightResponse
	err := c.cb.Execute(func() error {
		if c.callGRPC(ctx, c.evaluateInsight, req, &resp) {
			return nil
		}
		return c.doRawWithRetry(ctx, http.MethodPost, "/v1/insights", req, &resp)
	})
	if err != nil {
		return nil, err
	}
	return &resp, nil
}

type grpcCall func(ctx context.Context, in *smartpotv1.JsonBody, opts ...grpc.CallOption) (*smartpotv1.JsonBody, error)

func (c *Client) evaluateInsight(ctx context.Context, in *smartpotv1.JsonBody, opts ...grpc.CallOption) (*smartpotv1.JsonBody, error) {
	return c.grpcClient.EvaluateInsight(ctx, in, opts...)
}

func (c *Client) analyzeFleet(ctx context.Context, in *smartpotv1.JsonBody, opts ...grpc.CallOption) (*smartpotv1.JsonBody, error) {
	return c.grpcClient.AnalyzeFleet(ctx, in, opts...)
}

// callGRPC envía el cuerpo JSON por gRPC con el token en los metadatos. Devuelve
// false si no hay gRPC o si la llamada falla, para que el llamador use REST. El
// deadline es corto (1,5 s): si el socket UNIX no responde, el respaldo REST
// arranca de inmediato y no se suman 5 s + 5 s con la IA caída.
func (c *Client) callGRPC(ctx context.Context, call grpcCall, req, out any) bool {
	if c.grpcClient == nil {
		return false
	}
	if now := c.clock().UnixNano(); now < c.grpcDownUntil.Load() {
		return false
	}
	body, err := json.Marshal(req)
	if err != nil {
		return false
	}
	callCtx, cancel := context.WithTimeout(metadata.AppendToOutgoingContext(ctx, "authorization", "Bearer "+c.token), c.grpcTimeout)
	defer cancel()
	res, err := call(callCtx, &smartpotv1.JsonBody{Json: body})
	if err == nil {
		err = json.Unmarshal(res.GetJson(), out)
	}
	if err != nil {
		c.warnFallback(err)
		// Se evita pagar el deadline corto en cada petición mientras el socket
		// siga caído; se vuelve a probar pasado el periodo de gracia.
		c.grpcDownUntil.Store(c.clock().Add(grpcDownPeriod).UnixNano())
		return false
	}
	c.grpcDownUntil.Store(0)
	return true
}

// warnFallback avisa como mucho una vez por minuto que gRPC falló y se usa REST.
func (c *Client) warnFallback(err error) {
	now := c.clock().UnixNano()
	last := c.lastFallback.Load()
	if now-last < int64(time.Minute) || !c.lastFallback.CompareAndSwap(last, now) {
		return
	}
	slog.Warn("gRPC client for AI did not respond; using REST", "code", status.Code(err).String(), "err", err)
}

// Fleet analiza todos los cultivos de una cuenta.
func (c *Client) Fleet(ctx context.Context, req FleetRequest) (*FleetResponse, error) {
	if err := c.requireEnabled(); err != nil {
		return nil, err
	}
	var resp FleetResponse
	err := c.cb.Execute(func() error {
		if c.callGRPC(ctx, c.analyzeFleet, req, &resp) {
			return nil
		}
		return c.doRawWithRetry(ctx, http.MethodPost, "/v1/fleet", req, &resp)
	})
	if err != nil {
		return nil, err
	}
	return &resp, nil
}

// learningResponse es lo que confirma el proxy del Trainer. Un 200 con
// received > 0 y stored == 0 significa que el Trainer estaba caído y el proxy
// devolvió el respaldo vacío: el lote debe reencolarse, no darse por guardado.
type learningResponse struct {
	Received int `json:"received"`
	Stored   int `json:"stored"`
}

// Learn envía un lote de lecturas reales para el aprendizaje continuo.
// No comparte el breaker de inferencia: un 503 del Trainer no debe cortar Insights ni Fleet.
func (c *Client) Learn(ctx context.Context, batch LearningBatch) error {
	if err := c.requireEnabled(); err != nil {
		return err
	}
	var resp learningResponse
	if err := c.doRawWithRetry(ctx, http.MethodPost, "/v1/learning/readings", batch, &resp); err != nil {
		return err
	}
	if resp.Received > 0 && resp.Stored == 0 {
		return apperr.Unavailable("The AI trainer did not store the learning batch")
	}
	return nil
}

// Forget borra del aprendizaje las lecturas de un cultivo eliminado (best-effort, aislado del breaker).
func (c *Client) Forget(ctx context.Context, cropID string) {
	if !c.enabled {
		return
	}
	if err := c.doRawWithRetry(ctx, http.MethodDelete, "/v1/learning/crops/"+cropID, nil, nil); err != nil {
		slog.Warn("could not forget crop readings in AI service", "cropId", cropID, "err", err)
	}
}

// LearningStatusJSON devuelve lo aprendido (agregado por especie), cacheado y aislado del breaker de inferencia.
func (c *Client) LearningStatusJSON(ctx context.Context) (string, error) {
	if err := c.requireEnabled(); err != nil {
		return "", err
	}
	return c.cachedGetWithPolicy(ctx, "ai:learning-status", "/v1/learning/status", learningTTL, false)
}

// CropProfilesJSON devuelve los rangos óptimos por especie, cacheados 1 h y protegidos contra Cache Stampede.
func (c *Client) CropProfilesJSON(ctx context.Context) (string, error) {
	if err := c.requireEnabled(); err != nil {
		return "", err
	}
	return c.cachedGetWithPolicy(ctx, "ai:crop-profiles", "/v1/crop-profiles", profilesTTL, true)
}

// IsHealthy prueba el transporte activo y cachea el resultado con TTL distinto
// según sea positivo o negativo. No pasa por el breaker: la sonda debe ver el
// estado real aunque el circuito esté abierto por peticiones de negocio.
func (c *Client) IsHealthy() bool {
	if !c.enabled {
		return false
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	now := c.clock()
	ttl := healthUpTTL
	if !c.healthy {
		ttl = healthDownTTL
	}
	if !c.healthCheckedAt.IsZero() && now.Before(c.healthCheckedAt.Add(ttl)) {
		return c.healthy
	}
	c.healthy = c.probeHealth()
	c.healthCheckedAt = now
	return c.healthy
}

// probeHealth usa el estado READY de gRPC (la IA ya habló por ese transporte) o,
// si no, el /health REST con un deadline corto.
func (c *Client) probeHealth() bool {
	if c.grpcConn != nil && c.clock().UnixNano() >= c.grpcDownUntil.Load() &&
		c.grpcConn.GetState() == connectivity.Ready {
		return true
	}
	ctx, cancel := context.WithTimeout(context.Background(), grpcCallTimeout)
	defer cancel()
	return c.doRaw(ctx, http.MethodGet, "/health", nil, nil) == nil
}

func (c *Client) cachedGet(ctx context.Context, key, path string, ttl time.Duration) (string, error) {
	return c.cachedGetWithPolicy(ctx, key, path, ttl, true)
}

func (c *Client) cachedGetWithPolicy(ctx context.Context, key, path string, ttl time.Duration, useBreaker bool) (string, error) {
	if cached, ok := c.cache.Get(key); ok {
		return cached, nil
	}

	// Singleflight: si hay múltiples solicitudes concurrentes, solo una hace la petición HTTP
	// y no hereda la cancelación de un llamador aislado hacia el resto de seguidores.
	val, err := c.sf.Do(key, func() (any, error) {
		if cached, ok := c.cache.Get(key); ok {
			return cached, nil
		}
		opTimeout := c.timeout * 2
		if opTimeout < 10*time.Second {
			opTimeout = 10 * time.Second
		}
		opCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), opTimeout)
		defer cancel()
		var body string
		var err error
		if useBreaker {
			body, err = c.getRaw(opCtx, path)
		} else {
			err = c.doRawWithRetry(opCtx, http.MethodGet, path, nil, &body)
		}
		if err != nil {
			return "", err
		}
		c.cache.Put(key, body, ttl)
		c.cache.Put(key+staleCacheSuffix, body, staleTTLFor(ttl))
		return body, nil
	})
	if err != nil {
		if stale, ok := c.cache.Get(key + staleCacheSuffix); ok {
			slog.Warn("serving stale AI cache after upstream error", "path", path, "err", err)
			return stale, nil
		}
		return "", err
	}
	return val.(string), nil
}

func staleTTLFor(ttl time.Duration) time.Duration {
	if s := ttl * 30; s > minStaleTTL {
		return s
	}
	return minStaleTTL
}

func (c *Client) getRaw(ctx context.Context, path string) (string, error) {
	var body string
	err := c.do(ctx, http.MethodGet, path, nil, &body)
	return body, err
}

func (c *Client) do(ctx context.Context, method, path string, body, out any) error {
	return c.cb.Execute(func() error {
		return c.doRawWithRetry(ctx, method, path, body, out)
	})
}

// doRawWithRetry reintenta solo las lecturas idempotentes (GET) ante fallos
// transitorios. Un 4xx del cliente no se reintenta ni lo cuenta el breaker.
func (c *Client) doRawWithRetry(ctx context.Context, method, path string, body, out any) error {
	isIdempotent := method == http.MethodGet
	return RetryWithBackoff(ctx, 2, 50*time.Millisecond, func(err error) bool {
		return isIdempotent && isTransientError(err)
	}, func() error {
		return c.doRaw(ctx, method, path, body, out)
	})
}

func (c *Client) doRaw(ctx context.Context, method, path string, body, out any) error {
	var reader io.Reader
	if body != nil {
		data, err := json.Marshal(body)
		if err != nil {
			return apperr.Unavailable(unavailableMsg)
		}
		reader = bytes.NewReader(data)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.baseURL+path, reader)
	if err != nil {
		return apperr.Unavailable(unavailableMsg)
	}
	req.Header.Set("Authorization", "Bearer "+c.token)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	client := c.http
	if path == "/v1/learning/readings" {
		client = c.learningHTTP
	}
	resp, err := client.Do(req)
	if err != nil {
		slog.Warn("AI service request failed", "path", path, "err", err)
		return apperr.Unavailable(unavailableMsg)
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		if resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden {
			slog.Error("AI service authentication failed", "status", resp.StatusCode, "path", path)
			return apperr.Unavailable(unavailableMsg)
		}
		// Se preserva el código real (400, 404…) en vez de colapsarlo a 503.
		raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1024))
		return apperr.New(resp.StatusCode, upstreamMessage(raw, resp.StatusCode))
	}
	if out != nil {
		if strPtr, ok := out.(*string); ok {
			rawBytes, _ := io.ReadAll(resp.Body)
			*strPtr = string(rawBytes)
			return nil
		}
		if err := json.NewDecoder(resp.Body).Decode(out); err != nil {
			return apperr.Unavailable(unavailableMsg)
		}
	} else {
		_, _ = io.Copy(io.Discard, resp.Body)
	}
	return nil
}

func (c *Client) requireEnabled() error {
	if !c.enabled {
		return apperr.Unavailable(disabledMsg)
	}
	return nil
}

// upstreamMessage extrae el mensaje de un error JSON de la IA y, si no lo hay,
// usa la frase estándar del código HTTP.
func upstreamMessage(raw []byte, status int) string {
	var payload struct {
		Error   string `json:"error"`
		Message string `json:"message"`
	}
	if json.Unmarshal(raw, &payload) == nil {
		if payload.Message != "" {
			return payload.Message
		}
		if payload.Error != "" {
			return payload.Error
		}
	}
	return http.StatusText(status)
}
