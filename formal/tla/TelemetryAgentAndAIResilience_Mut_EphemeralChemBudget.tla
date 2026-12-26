---------- MODULE TelemetryAgentAndAIResilience_Mut_EphemeralChemBudget ----------
\* Mutación negativa (reproduce el bug H13 real en SmartPot-API/internal/ai/agent.go:142-160):
\* el presupuesto diario de 3 dosis químicas depende únicamente de Valkey efímero;
\* un reinicio de Valkey reinicia el contador a 0 y permite superar el límite de seguridad.

EXTENDS TelemetryAgentAndAIResilience

AgentChemicalDoseCacheOnly ==
    /\ mode = "AGENT_DOSING"
    /\ cacheChemDoses < DailyChemLimit
    /\ cacheChemDoses' = cacheChemDoses + 1
    /\ dbChemDoses' = dbChemDoses + 1
    /\ chemicalDosesExecuted' = chemicalDosesExecuted + 1
    /\ UNCHANGED <<mode, clock, cbState, cbFailures, cbGen, cbLastFailAt, cbHalfOpenBusy,
                   wCbState, wCbGen, staleSuccessClosedOpen, sfInFlight, wSfState,
                   valkeyUp, nightUvActivated, zeroPhDosed, batchQueued, batchDropped,
                   dbHealthy, sseSubState, sseInMap, sseStreamsClosed, sseDoubleClose,
                   luaBaselinePh, luaMissingCorrupted>>

NextMut ==
    \/ AgentChemicalDoseCacheOnly
    \/ AgentValkeyRestart
    \/ TerminalIdle

SpecMut == Init /\ [][NextMut]_vars

=============================================================================
