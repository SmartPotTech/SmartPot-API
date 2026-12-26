---------- MODULE TelemetryAgentAndAIResilience_Mut_BreakerPanicAndStaleRace ----------
\* Mutación negativa (reproduce el bug H12 real en SmartPot-API/internal/ai/resilience.go:84-138):
\* 1) Un pánico en fn() durante HALF_OPEN no limpia halfOpenBusy (sin defer), atascando el breaker.
\* 2) Un éxito obsoleto de una petición entrada en CLOSED cierra un circuito que otro worker abrió.

EXTENDS TelemetryAgentAndAIResilience

CbFinishPanicNoDefer(w) ==
    /\ mode = "BREAKER_SF"
    /\ wCbState[w] = "HALF_OPEN_EXEC"
    /\ wCbState' = [wCbState EXCEPT ![w] = "IDLE"]
    \* Sin defer: cbHalfOpenBusy permanece en TRUE para siempre.
    /\ UNCHANGED <<mode, clock, cbState, cbFailures, cbGen, cbLastFailAt, cbHalfOpenBusy,
                   wCbGen, staleSuccessClosedOpen, sfInFlight, wSfState, dbChemDoses,
                   cacheChemDoses, valkeyUp, chemicalDosesExecuted, nightUvActivated,
                   zeroPhDosed, batchQueued, batchDropped, dbHealthy, sseSubState,
                   sseInMap, sseStreamsClosed, sseDoubleClose, luaBaselinePh,
                   luaMissingCorrupted>>

CbFinishSuccessNoGen(w) ==
    /\ mode = "BREAKER_SF"
    /\ wCbState[w] \in {"CLOSED_EXEC", "HALF_OPEN_EXEC"}
    /\ wCbState' = [wCbState EXCEPT ![w] = "IDLE"]
    /\ cbHalfOpenBusy' = FALSE
    /\ staleSuccessClosedOpen' = (staleSuccessClosedOpen \/ (cbState = "OPEN"))
    /\ cbState' = "CLOSED"
    /\ cbFailures' = 0
    /\ UNCHANGED <<mode, clock, cbGen, cbLastFailAt, wCbGen, sfInFlight, wSfState,
                   dbChemDoses, cacheChemDoses, valkeyUp, chemicalDosesExecuted,
                   nightUvActivated, zeroPhDosed, batchQueued, batchDropped, dbHealthy,
                   sseSubState, sseInMap, sseStreamsClosed, sseDoubleClose,
                   luaBaselinePh, luaMissingCorrupted>>

NextMut ==
    \/ \E w \in Workers : CbEnterClosed(w)
    \/ CbCooldownToHalfOpen
    \/ \E w \in Workers : CbEnterHalfOpen(w)
    \/ \E w \in Workers : CbFinishFail(w)
    \/ \E w \in Workers : CbFinishSuccessNoGen(w)
    \/ \E w \in Workers : CbFinishPanicNoDefer(w)
    \/ AdvanceClock
    \/ TerminalIdle

SpecMut == Init /\ [][NextMut]_vars

=============================================================================
