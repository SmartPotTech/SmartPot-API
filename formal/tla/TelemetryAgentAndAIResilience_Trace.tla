------------------ MODULE TelemetryAgentAndAIResilience_Trace ------------------
\* Validación de trazas reales (NDJSON) emitidas por SmartPot-API/internal/ai y readings
\* contra la especificación TelemetryAgentAndAIResilience.

EXTENDS TelemetryAgentAndAIResilience, Sequences, Json, IOUtils

VARIABLE l

traceVars == <<vars, l>>

Trace == ndJsonDeserialize(IOEnv.JSON)

TraceInit ==
    /\ Init
    /\ mode = Trace[1].mode
    /\ l = 1

StepMatches(ev) ==
    CASE ev.action = "CbEnterClosed" ->
            /\ CbEnterClosed(ev.worker)
      [] ev.action = "CbCooldownToHalfOpen" ->
            /\ CbCooldownToHalfOpen
            /\ cbState' = "HALF_OPEN"
      [] ev.action = "CbEnterHalfOpen" ->
            /\ CbEnterHalfOpen(ev.worker)
            /\ cbHalfOpenBusy'
      [] ev.action = "CbFinishFail" ->
            /\ CbFinishFail(ev.worker)
            /\ cbState' = ev.state
      [] ev.action = "CbFinishSuccess" ->
            /\ CbFinishSuccess(ev.worker)
            /\ cbState' = ev.state
      [] ev.action = "CbFinishPanic" ->
            /\ CbFinishPanic(ev.worker)
            /\ cbState' = "OPEN"
            /\ ~cbHalfOpenBusy'
      [] ev.action = "SfEnter" ->
            /\ SfEnter(ev.worker)
      [] ev.action = "SfFinishOrPanic" ->
            /\ SfFinishOrPanic(ev.worker)
            /\ ~sfInFlight'
      [] ev.action = "AgentChemicalDose" ->
            /\ AgentChemicalDose(ev.dispatchOk)
            /\ chemicalDosesExecuted' = ev.doses
      [] ev.action = "AgentValkeyRestart" ->
            /\ AgentValkeyRestart
            /\ cacheChemDoses' = 0
      [] ev.action = "AiEvaluateSafetyGuards" ->
            /\ AiEvaluateSafetyGuards(ev.resting, ev.phZero)
      [] ev.action = "BatchEnqueueReading" ->
            /\ BatchEnqueueReading
      [] ev.action = "BatchFlush" ->
            /\ BatchFlush
      [] ev.action = "SseSubscribe" ->
            /\ SseSubscribe
      [] ev.action = "SseUnsubscribe" ->
            /\ SseUnsubscribe
      [] ev.action = "SseCloseStreams" ->
            /\ SseCloseStreams
      [] ev.action = "LuaDeadbandUpdate" ->
            /\ LuaDeadbandUpdate(ev.phPresent)
      [] ev.action = "AdvanceClock" ->
            /\ AdvanceClock
      [] OTHER -> FALSE

TraceStep ==
    /\ l <= Len(Trace)
    /\ StepMatches(Trace[l])
    /\ l' = l + 1

TraceDone ==
    /\ l > Len(Trace)
    /\ UNCHANGED traceVars

TraceNext == TraceStep \/ TraceDone

TraceSpec == TraceInit /\ [][TraceNext]_traceVars

=============================================================================
