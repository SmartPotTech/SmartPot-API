[English](#english) | [Español](#español)

# SmartPot-API Formal Verification

---

<a id="english"></a>

## English

This directory holds the four service-level TLA+ specifications owned by `SmartPot-API`, their 14 negative mutation models (proving invariant non-vacuity), and their 4 trace-validation specs (`*_Trace.tla`):

- `tla/CyberPhysicalCommandLoop.tla`: Command lifecycle (`internal/commands/service.go`, `internal/storage/postgres/commands.go`), monotonic late-ACK reconciliation (`H1`), critical actuator 3600 s cap (`H2`), `AckHistory` QoS 1 deduplication (`H3`), and in-flight liveness (`H4`).
- `tla/MqttAuthnKeyRotationAndEviction.tla`: Delegated EMQX authn (`internal/mqtt/authn.go`), HMAC cache generation fence (`H5`), paginated EMQX kick (`H6`), stale capabilities on LWT and ordered Gateway shard drain (`H7`).
- `tla/AuthSessionMcpAndQuotas.tla`: JWT session revocation/versioning under Valkey restarts (`H8`), atomic password-reset token consume (`H9`), `pg_advisory_xact_lock` crop/connection quotas (`H10`), and MCP scope/redaction guarantees (`H11`).
- `tla/TelemetryAgentAndAIResilience.tla`: Generation-fenced, panic-safe `CircuitBreaker` (`H12`), PostgreSQL-backed 24 h chemical dosing budget (`H13`), readings batch worker, SSE channel lifecycle, and Valkey Lua deadband preservation (`H14`).

### Running Locally

```bash
# Run all SmartPot-API positive specs and negative mutations via the central runner
python ../.github/tools/formal/run_tlc.py --suite ../.github/tools/formal/suite.json --filter CyberPhysicalCommandLoop

# Emit real Go NDJSON execution traces (zero cost when SMARTPOT_TLA_TRACE_DIR is unset)
SMARTPOT_TLA_TRACE_DIR=/tmp/smartpot-traces go test -count=1 -run 'TestTlaTrace' \
  ./internal/commands ./internal/mqtt ./internal/security ./internal/ai

# Validate an emitted trace against its TLA+ trace spec
python ../.github/tools/formal/run_tlc.py \
  --spec formal/tla/CyberPhysicalCommandLoop_Trace.tla \
  --trace-file /tmp/smartpot-traces/cyber_physical_api.ndjson --coverage 0 --workers 1
```

---

<a id="español"></a>

## Español

Este directorio contiene las cuatro especificaciones TLA+ propiedad de `SmartPot-API`, sus 14 mutaciones negativas (que prueban la no vacuidad de los invariantes) y sus 4 especificaciones de validación de trazas (`*_Trace.tla`):

- `tla/CyberPhysicalCommandLoop.tla`: Ciclo de vida de comandos (`internal/commands/service.go`, `internal/storage/postgres/commands.go`), reconciliación monótona de ACK tardío (`H1`), tope de 3600 s en actuadores críticos (`H2`), deduplicación QoS 1 en `AckHistory` (`H3`) y vivacidad en vuelo (`H4`).
- `tla/MqttAuthnKeyRotationAndEviction.tla`: Autenticación delegada EMQX (`internal/mqtt/authn.go`), barrera de generación en caché HMAC (`H5`), expulsión paginada en EMQX (`H6`), capacidades obsoletas en LWT y drenado ordenado de shards en Gateway (`H7`).
- `tla/AuthSessionMcpAndQuotas.tla`: Revocación/versionado JWT ante reinicios de Valkey (`H8`), consumo atómico de recuperación de contraseña (`H9`), cuotas con `pg_advisory_xact_lock` (`H10`) y garantías de alcances/redacción MCP (`H11`).
- `tla/TelemetryAgentAndAIResilience.tla`: `CircuitBreaker` con generación y protección ante pánico (`H12`), presupuesto diario químico respaldado en PostgreSQL (`H13`), worker de lotes, ciclo de vida SSE y preservación de métricas ausentes en Lua (`H14`).

### Ejecución Local

```bash
# Ejecutar especificaciones positivas y mutaciones negativas mediante el runner central
python ../.github/tools/formal/run_tlc.py --suite ../.github/tools/formal/suite.json --filter CyberPhysicalCommandLoop

# Emitir trazas NDJSON reales desde pruebas Go (costo cero sin SMARTPOT_TLA_TRACE_DIR)
SMARTPOT_TLA_TRACE_DIR=/tmp/smartpot-traces go test -count=1 -run 'TestTlaTrace' \
  ./internal/commands ./internal/mqtt ./internal/security ./internal/ai

# Validar una traza emitida contra su especificación *_Trace.tla
python ../.github/tools/formal/run_tlc.py \
  --spec formal/tla/CyberPhysicalCommandLoop_Trace.tla \
  --trace-file /tmp/smartpot-traces/cyber_physical_api.ndjson --coverage 0 --workers 1
```
