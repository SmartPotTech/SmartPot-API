---------- MODULE TelemetryAgentAndAIResilience_Mut_LuaZeroOverwrite ----------
\* Mutación negativa (reproduce el bug H14 real en SmartPot-Cache/lua/smartpot_functions.lua:38-44):
\* al faltar una métrica opcional (nil), HSET escribe tostring(ph or 0.0) corrompiendo la línea base.

EXTENDS TelemetryAgentAndAIResilience

LuaDeadbandZeroOverwrite(phPresent) ==
    /\ mode = "BATCH_SSE_LUA"
    /\ LET nextVal == IF phPresent THEN "REAL_7" ELSE "ZERO"
       IN
       /\ luaBaselinePh' = nextVal
       /\ luaMissingCorrupted' = (luaMissingCorrupted \/ (~phPresent /\ nextVal = "ZERO"))
    /\ UNCHANGED <<mode, clock, cbState, cbFailures, cbGen, cbLastFailAt, cbHalfOpenBusy,
                   wCbState, wCbGen, staleSuccessClosedOpen, sfInFlight, wSfState,
                   dbChemDoses, cacheChemDoses, valkeyUp, chemicalDosesExecuted,
                   nightUvActivated, zeroPhDosed, batchQueued, batchDropped, dbHealthy,
                   sseSubState, sseInMap, sseStreamsClosed, sseDoubleClose>>

NextMut ==
    \/ \E phPresent \in BOOLEAN : LuaDeadbandZeroOverwrite(phPresent)
    \/ TerminalIdle

SpecMut == Init /\ [][NextMut]_vars

=============================================================================
