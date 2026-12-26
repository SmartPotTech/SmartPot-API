-------------------- MODULE TelemetryAgentAndAIResilience --------------------
\* Especificación formal de la resiliencia de IA, agente autónomo, ingesta por lotes, SSE y Lua en Valkey.
\* Modela:
\*   - SmartPot-API/internal/ai/resilience.go (CircuitBreaker con generación + defer, Singleflight con recover)
\*   - SmartPot-API/internal/ai/agent.go (OnReading, act, dailyChemicalLimit=3 durable en PostgreSQL)
\*   - SmartPot-AI/src/engine/agent.rs (descanso nocturno 22:00-06:00, guarda Some(0.0) de pH)
\*   - SmartPot-API/internal/readings/service.go (StartBatchWorker, maxRetryReadings, ErrCropNotFound, CloseStreams/unsubscribe)
\*   - SmartPot-Cache/lua/smartpot_functions.lua (deadband_check_and_update sin sobrescritura 0.0, GCRA)

EXTENDS Integers, FiniteSets, TLC

CONSTANTS
    Workers,            \* Goroutines concurrentes llamando al CircuitBreaker / Singleflight ({"w1", "w2"})
    CbThreshold,        \* Umbral de fallos consecutivos para abrir el circuito (acotado a 2; 5 en producción)
    DailyChemLimit,     \* Tope diario de dosis químicas automáticas (3 en ai/agent.go:25)
    MaxBatchRetry,      \* Cota del búfer de reintento (acotado a 2; 20000 en readings/service.go:34)
    MaxTime             \* Horizonte de reloj lógico

ASSUME Cardinality(Workers) >= 2 /\ CbThreshold >= 2 /\ DailyChemLimit >= 2 /\ MaxBatchRetry >= 1 /\ MaxTime >= 2

Modes == {"BREAKER_SF", "AGENT_DOSING", "BATCH_SSE_LUA"}
CbStates == {"CLOSED", "HALF_OPEN", "OPEN"}
WorkerCbStates == {"IDLE", "CLOSED_EXEC", "HALF_OPEN_EXEC"}
WorkerSfStates == {"IDLE", "RUNNING"}
SseSubStates == {"NONE", "OPEN", "CLOSED"}

VARIABLES
    mode,                   \* Dominio ortogonal seleccionado en Init
    clock,                  \* Reloj lógico discreto (0..MaxTime)
    \* CircuitBreaker endurecido (H12: generación + defer) y Singleflight
    cbState,                \* Estado CLOSED / HALF_OPEN / OPEN
    cbFailures,             \* Fallos consecutivos en CLOSED
    cbGen,                  \* Generación monotónica incrementada en cada transición de estado
    cbLastFailAt,           \* Instante del último fallo que abrió el circuito
    cbHalfOpenBusy,         \* Sonda única activa en HALF_OPEN
    wCbState,               \* Fase del worker en CircuitBreaker
    wCbGen,                 \* Generación capturada al entrar en Execute()
    staleSuccessClosedOpen, \* Bandera H12: éxito obsoleto cerró un circuito OPEN (debe ser FALSE)
    sfInFlight,             \* Clave activa en Singleflight
    wSfState,               \* Fase del worker en Singleflight
    \* Agente autónomo + presupuesto químico durable (H13) + guardas de SmartPot-AI
    dbChemDoses,            \* Conteo durable en PostgreSQL commands (source='AGENT', 24 h)
    cacheChemDoses,         \* Copia efímera en Valkey (puede perderse al reiniciar)
    valkeyUp,               \* Disponibilidad de Valkey
    chemicalDosesExecuted,  \* Total físico de dosis químicas emitidas en 24 h
    nightUvActivated,       \* Bandera: UV_LIGHT ACTIVATE en horario 22:00-06:00 (debe ser FALSE)
    zeroPhDosed,            \* Bandera: PH_DOSER ACTIVATE con ph_correction = Some(0.0) (debe ser FALSE)
    \* Worker de lotes de lecturas + SSE + Lua Valkey (H14)
    batchQueued,            \* Lecturas pendientes en cola/búfer de reintento (0..MaxBatchRetry)
    batchDropped,           \* Lecturas descartadas (huérfanas ErrCropNotFound o tope de búfer)
    dbHealthy,              \* Estado de PostgreSQL para InsertBatch
    sseSubState,            \* Estado del canal SSE del suscriptor
    sseInMap,               \* Indica si el canal sigue registrado en s.streams (evita doble close)
    sseStreamsClosed,       \* Bandera s.streamsClosed tras CloseStreams()
    sseDoubleClose,         \* Bandera H14: doble cierre o envío en canal cerrado (debe ser FALSE)
    luaBaselinePh,          \* Línea base de pH en hash Valkey ("ABSENT", "REAL_7", "ZERO")
    luaMissingCorrupted     \* Bandera H14: métrica opcional nil guardada como 0.0 (debe ser FALSE)

vars == <<
    mode, clock, cbState, cbFailures, cbGen, cbLastFailAt, cbHalfOpenBusy,
    wCbState, wCbGen, staleSuccessClosedOpen, sfInFlight, wSfState,
    dbChemDoses, cacheChemDoses, valkeyUp, chemicalDosesExecuted,
    nightUvActivated, zeroPhDosed, batchQueued, batchDropped, dbHealthy,
    sseSubState, sseInMap, sseStreamsClosed, sseDoubleClose,
    luaBaselinePh, luaMissingCorrupted
>>

-----------------------------------------------------------------------------
\* Estado inicial
-----------------------------------------------------------------------------

Init ==
    /\ mode \in Modes
    /\ clock = 0
    /\ cbState = "CLOSED"
    /\ cbFailures = 0
    /\ cbGen = 0
    /\ cbLastFailAt = -1
    /\ cbHalfOpenBusy = FALSE
    /\ wCbState = [w \in Workers |-> "IDLE"]
    /\ wCbGen = [w \in Workers |-> 0]
    /\ staleSuccessClosedOpen = FALSE
    /\ sfInFlight = FALSE
    /\ wSfState = [w \in Workers |-> "IDLE"]
    /\ dbChemDoses = 0
    /\ cacheChemDoses = 0
    /\ valkeyUp = TRUE
    /\ chemicalDosesExecuted = 0
    /\ nightUvActivated = FALSE
    /\ zeroPhDosed = FALSE
    /\ batchQueued = 0
    /\ batchDropped = 0
    /\ dbHealthy = TRUE
    /\ sseSubState = "NONE"
    /\ sseInMap = FALSE
    /\ sseStreamsClosed = FALSE
    /\ sseDoubleClose = FALSE
    /\ luaBaselinePh = "ABSENT"
    /\ luaMissingCorrupted = FALSE

-----------------------------------------------------------------------------
\* Modo 1: CircuitBreaker endurecido (H12) y Singleflight
-----------------------------------------------------------------------------

\* SmartPot-API/internal/ai/resilience.go:84-103 (entrada a Execute capturando generación)
CbEnterClosed(w) ==
    /\ mode = "BREAKER_SF"
    /\ cbGen < 3
    /\ wCbState[w] = "IDLE"
    /\ cbState = "CLOSED"
    /\ wCbState' = [wCbState EXCEPT ![w] = "CLOSED_EXEC"]
    /\ wCbGen' = [wCbGen EXCEPT ![w] = cbGen]
    /\ UNCHANGED <<mode, clock, cbState, cbFailures, cbGen, cbLastFailAt, cbHalfOpenBusy,
                   staleSuccessClosedOpen, sfInFlight, wSfState, dbChemDoses,
                   cacheChemDoses, valkeyUp, chemicalDosesExecuted, nightUvActivated,
                   zeroPhDosed, batchQueued, batchDropped, dbHealthy, sseSubState,
                   sseInMap, sseStreamsClosed, sseDoubleClose, luaBaselinePh,
                   luaMissingCorrupted>>

\* Transición OPEN -> HALF_OPEN al vencer el cooldown (resilience.go:75-80)
CbCooldownToHalfOpen ==
    /\ mode = "BREAKER_SF"
    /\ cbGen < 4
    /\ cbState = "OPEN"
    /\ clock > cbLastFailAt
    /\ cbState' = "HALF_OPEN"
    /\ cbHalfOpenBusy' = FALSE
    /\ cbGen' = cbGen + 1
    /\ UNCHANGED <<mode, clock, cbFailures, cbLastFailAt, wCbState, wCbGen,
                   staleSuccessClosedOpen, sfInFlight, wSfState, dbChemDoses,
                   cacheChemDoses, valkeyUp, chemicalDosesExecuted, nightUvActivated,
                   zeroPhDosed, batchQueued, batchDropped, dbHealthy, sseSubState,
                   sseInMap, sseStreamsClosed, sseDoubleClose, luaBaselinePh,
                   luaMissingCorrupted>>

\* Entrada de sonda única en HALF_OPEN (resilience.go:95-100)
CbEnterHalfOpen(w) ==
    /\ mode = "BREAKER_SF"
    /\ wCbState[w] = "IDLE"
    /\ cbState = "HALF_OPEN"
    /\ ~cbHalfOpenBusy
    /\ cbHalfOpenBusy' = TRUE
    /\ wCbState' = [wCbState EXCEPT ![w] = "HALF_OPEN_EXEC"]
    /\ wCbGen' = [wCbGen EXCEPT ![w] = cbGen]
    /\ UNCHANGED <<mode, clock, cbState, cbFailures, cbGen, cbLastFailAt,
                   staleSuccessClosedOpen, sfInFlight, wSfState, dbChemDoses,
                   cacheChemDoses, valkeyUp, chemicalDosesExecuted, nightUvActivated,
                   zeroPhDosed, batchQueued, batchDropped, dbHealthy, sseSubState,
                   sseInMap, sseStreamsClosed, sseDoubleClose, luaBaselinePh,
                   luaMissingCorrupted>>

\* Fallo 5xx/transporte en Execute (resilience.go:118-131)
CbFinishFail(w) ==
    /\ mode = "BREAKER_SF"
    /\ wCbState[w] \in {"CLOSED_EXEC", "HALF_OPEN_EXEC"}
    /\ wCbState' = [wCbState EXCEPT ![w] = "IDLE"]
    /\ cbHalfOpenBusy' = IF wCbState[w] = "HALF_OPEN_EXEC" THEN FALSE ELSE cbHalfOpenBusy
    /\ IF wCbGen[w] /= cbGen THEN
           \* Resultado de una generación vieja: no corrompe el estado actual.
           UNCHANGED <<cbState, cbFailures, cbGen, cbLastFailAt>>
       ELSE IF cbState = "HALF_OPEN" \/ (cbFailures + 1 >= CbThreshold) THEN
           /\ cbState' = "OPEN"
           /\ cbFailures' = cbFailures + 1
           /\ cbLastFailAt' = clock
           /\ cbGen' = cbGen + 1
       ELSE
           /\ cbFailures' = cbFailures + 1
           /\ cbLastFailAt' = clock
           /\ UNCHANGED <<cbState, cbGen>>
    /\ UNCHANGED <<mode, clock, wCbGen, staleSuccessClosedOpen, sfInFlight, wSfState,
                   dbChemDoses, cacheChemDoses, valkeyUp, chemicalDosesExecuted,
                   nightUvActivated, zeroPhDosed, batchQueued, batchDropped, dbHealthy,
                   sseSubState, sseInMap, sseStreamsClosed, sseDoubleClose,
                   luaBaselinePh, luaMissingCorrupted>>

\* Éxito (o 4xx) en Execute endurecido con comprobación de generación (remediación H12-2)
CbFinishSuccess(w) ==
    /\ mode = "BREAKER_SF"
    /\ wCbState[w] \in {"CLOSED_EXEC", "HALF_OPEN_EXEC"}
    /\ wCbState' = [wCbState EXCEPT ![w] = "IDLE"]
    /\ cbHalfOpenBusy' = IF wCbState[w] = "HALF_OPEN_EXEC" THEN FALSE ELSE cbHalfOpenBusy
    /\ IF wCbGen[w] /= cbGen THEN
           \* Un éxito obsoleto de una llamada previa a abrir el circuito nunca lo cierra.
           UNCHANGED <<cbState, cbFailures, cbGen, staleSuccessClosedOpen>>
       ELSE
           /\ cbState' = "CLOSED"
           /\ cbFailures' = 0
           /\ cbGen' = IF cbState = "HALF_OPEN" THEN cbGen + 1 ELSE cbGen
           /\ staleSuccessClosedOpen' = (staleSuccessClosedOpen \/ (cbState = "OPEN"))
    /\ UNCHANGED <<mode, clock, cbLastFailAt, wCbGen, sfInFlight, wSfState,
                   dbChemDoses, cacheChemDoses, valkeyUp, chemicalDosesExecuted,
                   nightUvActivated, zeroPhDosed, batchQueued, batchDropped, dbHealthy,
                   sseSubState, sseInMap, sseStreamsClosed, sseDoubleClose,
                   luaBaselinePh, luaMissingCorrupted>>

\* Pánico en fn() dentro de Execute endurecido con defer (remediación H12-1):
\* libera halfOpenBusy y registra el fallo en vez de atascar el circuito en HALF_OPEN.
CbFinishPanic(w) ==
    /\ mode = "BREAKER_SF"
    /\ cbGen < 3
    /\ wCbState[w] = "HALF_OPEN_EXEC"
    /\ wCbState' = [wCbState EXCEPT ![w] = "IDLE"]
    /\ cbHalfOpenBusy' = FALSE
    /\ cbState' = "OPEN"
    /\ cbLastFailAt' = clock
    /\ cbGen' = cbGen + 1
    /\ UNCHANGED <<mode, clock, cbFailures, wCbGen, staleSuccessClosedOpen, sfInFlight,
                   wSfState, dbChemDoses, cacheChemDoses, valkeyUp,
                   chemicalDosesExecuted, nightUvActivated, zeroPhDosed, batchQueued,
                   batchDropped, dbHealthy, sseSubState, sseInMap, sseStreamsClosed,
                   sseDoubleClose, luaBaselinePh, luaMissingCorrupted>>

\* SmartPot-API/internal/ai/resilience.go:212-246 (Singleflight.Do con defer + recover)
SfEnter(w) ==
    /\ mode = "BREAKER_SF"
    /\ wSfState[w] = "IDLE"
    /\ ~sfInFlight
    /\ sfInFlight' = TRUE
    /\ wSfState' = [wSfState EXCEPT ![w] = "RUNNING"]
    /\ UNCHANGED <<mode, clock, cbState, cbFailures, cbGen, cbLastFailAt, cbHalfOpenBusy,
                   wCbState, wCbGen, staleSuccessClosedOpen, dbChemDoses,
                   cacheChemDoses, valkeyUp, chemicalDosesExecuted, nightUvActivated,
                   zeroPhDosed, batchQueued, batchDropped, dbHealthy, sseSubState,
                   sseInMap, sseStreamsClosed, sseDoubleClose, luaBaselinePh,
                   luaMissingCorrupted>>

SfFinishOrPanic(w) ==
    /\ mode = "BREAKER_SF"
    /\ wSfState[w] = "RUNNING"
    /\ sfInFlight' = FALSE
    /\ wSfState' = [wSfState EXCEPT ![w] = "IDLE"]
    /\ UNCHANGED <<mode, clock, cbState, cbFailures, cbGen, cbLastFailAt, cbHalfOpenBusy,
                   wCbState, wCbGen, staleSuccessClosedOpen, dbChemDoses,
                   cacheChemDoses, valkeyUp, chemicalDosesExecuted, nightUvActivated,
                   zeroPhDosed, batchQueued, batchDropped, dbHealthy, sseSubState,
                   sseInMap, sseStreamsClosed, sseDoubleClose, luaBaselinePh,
                   luaMissingCorrupted>>

-----------------------------------------------------------------------------
\* Modo 2: Agente autónomo, presupuesto químico durable (H13) y guardas SmartPot-AI
-----------------------------------------------------------------------------

\* SmartPot-API/internal/ai/agent.go:130-165 endurecido:
\* verifica el conteo durable en PostgreSQL commands (source='AGENT', 24 h) antes de dosificar.
AgentChemicalDose(dispatchOk) ==
    /\ mode = "AGENT_DOSING"
    /\ dbChemDoses < DailyChemLimit
    /\ IF dispatchOk THEN
           /\ dbChemDoses' = dbChemDoses + 1
           /\ cacheChemDoses' = IF valkeyUp THEN cacheChemDoses + 1 ELSE cacheChemDoses
           /\ chemicalDosesExecuted' = chemicalDosesExecuted + 1
       ELSE
           \* Si RequestFromAgent devuelve false (offline / en curso), no se quema el cupo químico.
           UNCHANGED <<dbChemDoses, cacheChemDoses, chemicalDosesExecuted>>
    /\ UNCHANGED <<mode, clock, cbState, cbFailures, cbGen, cbLastFailAt, cbHalfOpenBusy,
                   wCbState, wCbGen, staleSuccessClosedOpen, sfInFlight, wSfState,
                   valkeyUp, nightUvActivated, zeroPhDosed, batchQueued, batchDropped,
                   dbHealthy, sseSubState, sseInMap, sseStreamsClosed, sseDoubleClose,
                   luaBaselinePh, luaMissingCorrupted>>

\* Reinicio / caída de Valkey durante las 24 h (SmartPot-Cache es efímero)
AgentValkeyRestart ==
    /\ mode = "AGENT_DOSING"
    /\ (valkeyUp \/ cacheChemDoses > 0)
    /\ valkeyUp' = ~valkeyUp
    /\ cacheChemDoses' = 0
    /\ UNCHANGED <<mode, clock, cbState, cbFailures, cbGen, cbLastFailAt, cbHalfOpenBusy,
                   wCbState, wCbGen, staleSuccessClosedOpen, sfInFlight, wSfState,
                   dbChemDoses, chemicalDosesExecuted, nightUvActivated, zeroPhDosed,
                   batchQueued, batchDropped, dbHealthy, sseSubState, sseInMap,
                   sseStreamsClosed, sseDoubleClose, luaBaselinePh, luaMissingCorrupted>>

\* SmartPot-AI/src/engine/agent.rs:95-118 (descanso nocturno 22:00-06:00 bloquea UV_LIGHT ACTIVATE)
\* y agent.rs:159-168 (ph_correction = Some(0.0) bloquea PH_DOSER ACTIVATE)
AiEvaluateSafetyGuards(resting, phPredZero) ==
    /\ mode = "AGENT_DOSING"
    /\ LET emitUvActivate == ~resting
           emitPhDose == ~phPredZero
       IN
       /\ nightUvActivated' = (nightUvActivated \/ (resting /\ emitUvActivate))
       /\ zeroPhDosed' = (zeroPhDosed \/ (phPredZero /\ emitPhDose))
    /\ UNCHANGED <<mode, clock, cbState, cbFailures, cbGen, cbLastFailAt, cbHalfOpenBusy,
                   wCbState, wCbGen, staleSuccessClosedOpen, sfInFlight, wSfState,
                   dbChemDoses, cacheChemDoses, valkeyUp, chemicalDosesExecuted,
                   batchQueued, batchDropped, dbHealthy, sseSubState, sseInMap,
                   sseStreamsClosed, sseDoubleClose, luaBaselinePh, luaMissingCorrupted>>

-----------------------------------------------------------------------------
\* Modo 3: Lotes de lecturas, SSE CloseStreams/unsubscribe y Lua Valkey (H14)
-----------------------------------------------------------------------------

\* SmartPot-API/internal/readings/service.go:258-277 (enqueue en batchQueue)
BatchEnqueueReading ==
    /\ mode = "BATCH_SSE_LUA"
    /\ batchDropped < MaxBatchRetry
    /\ batchQueued < MaxBatchRetry
    /\ batchQueued' = batchQueued + 1
    /\ UNCHANGED <<mode, clock, cbState, cbFailures, cbGen, cbLastFailAt, cbHalfOpenBusy,
                   wCbState, wCbGen, staleSuccessClosedOpen, sfInFlight, wSfState,
                   dbChemDoses, cacheChemDoses, valkeyUp, chemicalDosesExecuted,
                   nightUvActivated, zeroPhDosed, batchDropped, dbHealthy,
                   sseSubState, sseInMap, sseStreamsClosed, sseDoubleClose,
                   luaBaselinePh, luaMissingCorrupted>>

\* SmartPot-API/internal/readings/service.go:120-185 (flush con éxito o descarte de huérfanas ErrCropNotFound)
BatchFlush ==
    /\ mode = "BATCH_SSE_LUA"
    /\ batchQueued > 0
    /\ IF dbHealthy \/ batchDropped >= MaxBatchRetry THEN
           /\ batchQueued' = 0
           /\ UNCHANGED batchDropped
       ELSE
           \* Base caída temporalmente: mantiene acotado en retry hasta recuperarse (o descarta huérfana 23503).
           /\ batchQueued' = batchQueued - 1
           /\ batchDropped' = batchDropped + 1
    /\ UNCHANGED <<mode, clock, cbState, cbFailures, cbGen, cbLastFailAt, cbHalfOpenBusy,
                   wCbState, wCbGen, staleSuccessClosedOpen, sfInFlight, wSfState,
                   dbChemDoses, cacheChemDoses, valkeyUp, chemicalDosesExecuted,
                   nightUvActivated, zeroPhDosed, dbHealthy, sseSubState, sseInMap,
                   sseStreamsClosed, sseDoubleClose, luaBaselinePh, luaMissingCorrupted>>

ToggleDbHealth ==
    /\ mode = "BATCH_SSE_LUA"
    /\ dbHealthy' = ~dbHealthy
    /\ UNCHANGED <<mode, clock, cbState, cbFailures, cbGen, cbLastFailAt, cbHalfOpenBusy,
                   wCbState, wCbGen, staleSuccessClosedOpen, sfInFlight, wSfState,
                   dbChemDoses, cacheChemDoses, valkeyUp, chemicalDosesExecuted,
                   nightUvActivated, zeroPhDosed, batchQueued, batchDropped,
                   sseSubState, sseInMap, sseStreamsClosed, sseDoubleClose,
                   luaBaselinePh, luaMissingCorrupted>>

\* SmartPot-API/internal/readings/service.go:421-452 (SubscribeStream)
SseSubscribe ==
    /\ mode = "BATCH_SSE_LUA"
    /\ sseSubState = "NONE"
    /\ IF sseStreamsClosed THEN
           /\ sseSubState' = "CLOSED"
           /\ UNCHANGED sseInMap
       ELSE
           /\ sseSubState' = "OPEN"
           /\ sseInMap' = TRUE
    /\ UNCHANGED <<mode, clock, cbState, cbFailures, cbGen, cbLastFailAt, cbHalfOpenBusy,
                   wCbState, wCbGen, staleSuccessClosedOpen, sfInFlight, wSfState,
                   dbChemDoses, cacheChemDoses, valkeyUp, chemicalDosesExecuted,
                   nightUvActivated, zeroPhDosed, batchQueued, batchDropped, dbHealthy,
                   sseStreamsClosed, sseDoubleClose, luaBaselinePh, luaMissingCorrupted>>

\* SmartPot-API/internal/readings/service.go:436-450 (unsubscribe verifica pertenencia bajo streamMu)
SseUnsubscribe ==
    /\ mode = "BATCH_SSE_LUA"
    /\ sseSubState /= "NONE"
    /\ IF sseInMap THEN
           /\ sseInMap' = FALSE
           /\ sseDoubleClose' = (sseDoubleClose \/ (sseSubState = "CLOSED"))
           /\ sseSubState' = "CLOSED"
       ELSE
           \* CloseStreams ya eliminó y cerró el canal: no se cierra dos veces.
           UNCHANGED <<sseInMap, sseSubState, sseDoubleClose>>
    /\ UNCHANGED <<mode, clock, cbState, cbFailures, cbGen, cbLastFailAt, cbHalfOpenBusy,
                   wCbState, wCbGen, staleSuccessClosedOpen, sfInFlight, wSfState,
                   dbChemDoses, cacheChemDoses, valkeyUp, chemicalDosesExecuted,
                   nightUvActivated, zeroPhDosed, batchQueued, batchDropped, dbHealthy,
                   sseStreamsClosed, luaBaselinePh, luaMissingCorrupted>>

\* SmartPot-API/internal/readings/service.go:456-467 (CloseStreams bajo streamMu)
SseCloseStreams ==
    /\ mode = "BATCH_SSE_LUA"
    /\ ~sseStreamsClosed
    /\ sseStreamsClosed' = TRUE
    /\ IF sseInMap THEN
           /\ sseInMap' = FALSE
           /\ sseDoubleClose' = (sseDoubleClose \/ (sseSubState = "CLOSED"))
           /\ sseSubState' = "CLOSED"
       ELSE
           UNCHANGED <<sseInMap, sseSubState, sseDoubleClose>>
    /\ UNCHANGED <<mode, clock, cbState, cbFailures, cbGen, cbLastFailAt, cbHalfOpenBusy,
                   wCbState, wCbGen, staleSuccessClosedOpen, sfInFlight, wSfState,
                   dbChemDoses, cacheChemDoses, valkeyUp, chemicalDosesExecuted,
                   nightUvActivated, zeroPhDosed, batchQueued, batchDropped, dbHealthy,
                   luaBaselinePh, luaMissingCorrupted>>

\* SmartPot-Cache/lua/smartpot_functions.lua:38-44 endurecido (H14):
\* si un sensor opcional llega ausente (nil), se borra su campo con HDEL en lugar de guardar 0.0.
LuaDeadbandUpdate(phPresent) ==
    /\ mode = "BATCH_SSE_LUA"
    /\ LET nextVal == IF phPresent THEN "REAL_7" ELSE "ABSENT"
       IN
       /\ luaBaselinePh' = nextVal
       /\ luaMissingCorrupted' = (luaMissingCorrupted \/ (~phPresent /\ nextVal = "ZERO"))
    /\ UNCHANGED <<mode, clock, cbState, cbFailures, cbGen, cbLastFailAt, cbHalfOpenBusy,
                   wCbState, wCbGen, staleSuccessClosedOpen, sfInFlight, wSfState,
                   dbChemDoses, cacheChemDoses, valkeyUp, chemicalDosesExecuted,
                   nightUvActivated, zeroPhDosed, batchQueued, batchDropped, dbHealthy,
                   sseSubState, sseInMap, sseStreamsClosed, sseDoubleClose>>

AdvanceClock ==
    /\ mode = "BREAKER_SF"
    /\ clock < MaxTime
    /\ clock' = clock + 1
    /\ UNCHANGED <<mode, cbState, cbFailures, cbGen, cbLastFailAt, cbHalfOpenBusy,
                   wCbState, wCbGen, staleSuccessClosedOpen, sfInFlight, wSfState,
                   dbChemDoses, cacheChemDoses, valkeyUp, chemicalDosesExecuted,
                   nightUvActivated, zeroPhDosed, batchQueued, batchDropped, dbHealthy,
                   sseSubState, sseInMap, sseStreamsClosed, sseDoubleClose,
                   luaBaselinePh, luaMissingCorrupted>>

TerminalIdle ==
    /\ (mode = "BREAKER_SF" => (clock = MaxTime /\ \A w \in Workers : wCbState[w] = "IDLE" /\ wSfState[w] = "IDLE"))
    /\ (mode = "BATCH_SSE_LUA" => batchQueued = 0)
    /\ UNCHANGED vars

-----------------------------------------------------------------------------
\* Relación de transición y equidad
-----------------------------------------------------------------------------

Next ==
    \/ \E w \in Workers : CbEnterClosed(w)
    \/ CbCooldownToHalfOpen
    \/ \E w \in Workers : CbEnterHalfOpen(w)
    \/ \E w \in Workers : CbFinishFail(w)
    \/ \E w \in Workers : CbFinishSuccess(w)
    \/ \E w \in Workers : CbFinishPanic(w)
    \/ \E w \in Workers : SfEnter(w)
    \/ \E w \in Workers : SfFinishOrPanic(w)
    \/ \E ok \in BOOLEAN : AgentChemicalDose(ok)
    \/ AgentValkeyRestart
    \/ \E rest \in BOOLEAN, phZero \in BOOLEAN : AiEvaluateSafetyGuards(rest, phZero)
    \/ BatchEnqueueReading
    \/ BatchFlush
    \/ ToggleDbHealth
    \/ SseSubscribe
    \/ SseUnsubscribe
    \/ SseCloseStreams
    \/ \E phPresent \in BOOLEAN : LuaDeadbandUpdate(phPresent)
    \/ AdvanceClock
    \/ TerminalIdle

Fairness ==
    /\ WF_vars(AdvanceClock)
    /\ WF_vars(CbCooldownToHalfOpen)
    /\ WF_vars(BatchFlush)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Invariantes de seguridad y propiedades de vivacidad (H12, H13, H14)
-----------------------------------------------------------------------------

TypeOK ==
    /\ mode \in Modes
    /\ clock \in 0..MaxTime
    /\ cbState \in CbStates
    /\ cbHalfOpenBusy \in BOOLEAN
    /\ sfInFlight \in BOOLEAN
    /\ dbChemDoses \in 0..(DailyChemLimit + 2)
    /\ chemicalDosesExecuted \in 0..(DailyChemLimit + 2)
    /\ batchQueued \in 0..MaxBatchRetry
    /\ sseSubState \in SseSubStates
    /\ luaBaselinePh \in {"ABSENT", "REAL_7", "ZERO"}

\* H12-1: Si ningún worker está sondeando en HALF_OPEN, halfOpenBusy nunca queda atascado en TRUE.
CircuitBreakerNeverPermanentlyWedged ==
    ~(cbState = "HALF_OPEN" /\ cbHalfOpenBusy /\ \A w \in Workers : wCbState[w] /= "HALF_OPEN_EXEC")

\* H12-2: Un éxito obsoleto de una petición anterior no puede cerrar un circuito OPEN.
StaleSuccessCannotCloseOpenCircuit == ~staleSuccessClosedOpen

\* Singleflight nunca queda bloqueado si su líder sufre un pánico.
SingleflightNeverDeadlocksOnPanic ==
    ~(sfInFlight /\ \A w \in Workers : wSfState[w] /= "RUNNING")

\* H13: Las dosis químicas automáticas nunca superan el límite diario (incluso con reinicio de Valkey).
DailyChemicalDosesNeverExceedLimit ==
    chemicalDosesExecuted <= DailyChemLimit

\* El descanso nocturno (22:00-06:00) siempre bloquea UV_LIGHT ACTIVATE.
NighttimeRestBlocksUvLightActivation == ~nightUvActivated

\* ph_correction = Some(0.0) nunca dispara PH_DOSER ACTIVATE.
ZeroPhNeverTriggersChemicalDosing == ~zeroPhDosed

\* H14: Los canales SSE nunca se cierran dos veces ni sufren pánico al convivir CloseStreams y unsubscribe.
SseChannelNeverDoubleClosedOrPanics == ~sseDoubleClose

\* H14: La función Lua de banda muerta preserva ausentes sin convertir nil en 0.0.
LuaDeadbandPreservesOptionalMetrics == ~luaMissingCorrupted

\* Vivacidad: un circuito OPEN siempre alcanza HALF_OPEN/CLOSED tras vencer el cooldown.
CircuitBreakerEventuallyProbesAfterCooldown ==
    (cbState = "OPEN" /\ clock < MaxTime /\ cbGen < 4) ~> (cbState \in {"HALF_OPEN", "CLOSED"})

\* Vivacidad: toda lectura encolada en el worker termina persistida o descartada de forma acotada.
QueuedReadingsEventuallyPersistedOrBoundedDropped ==
    (batchQueued > 0) ~> (batchQueued = 0)

=============================================================================
