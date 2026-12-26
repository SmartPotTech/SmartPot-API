----------------- MODULE MqttAuthnKeyRotationAndEviction_Trace -----------------
\* Validación de trazas reales (NDJSON) emitidas por SmartPot-API/internal/mqtt
\* contra la especificación MqttAuthnKeyRotationAndEviction.

EXTENDS MqttAuthnKeyRotationAndEviction, Sequences, Json, IOUtils

VARIABLE l

traceVars == <<vars, l>>

Trace == ndJsonDeserialize(IOEnv.JSON)

TraceInit ==
    /\ Init
    /\ l = 1

StepMatches(ev) ==
    CASE ev.action = "AuthnCacheHit" ->
            /\ AuthnCacheHit(ev.worker, ev.crop, ev.client, ev.key)
            /\ sessionKey'[<<ev.crop, ev.client>>] = ev.key
      [] ev.action = "AuthnStartDbLookup" ->
            /\ AuthnStartDbLookup(ev.worker, ev.crop, ev.client, ev.key)
            /\ workerState'[ev.worker] = "READ_DB"
      [] ev.action = "AuthnFinishDbLookup" ->
            /\ AuthnFinishDbLookup(ev.worker)
            /\ (IF ev.allowed
                THEN sessionKey'[<<ev.crop, ev.client>>] = ev.key /\ cacheKey'[ev.crop] = ev.key
                ELSE cacheKey'[ev.crop] /= ev.key)
      [] ev.action = "RotateDeviceKey" ->
            /\ RotateDeviceKey
            /\ cacheKey'[PrimaryCrop] = "NONE"
      [] ev.action = "DeleteCrop" ->
            /\ DeleteCrop
            /\ ~cropAlive'[PrimaryCrop]
      [] ev.action = "EmqxPaginatedKick" ->
            /\ EmqxPaginatedKick(ev.crop)
            /\ ev.crop \notin evictPending'
      [] ev.action = "DevicePublishCapabilities" ->
            /\ DevicePublishCapabilities
            /\ deviceOnline' /\ capsDeclared' /\ ~capsStale'
      [] ev.action = "DeviceOfflineLWT" ->
            /\ DeviceOfflineLWT
            /\ ~deviceOnline' /\ capsStale'
      [] ev.action = "GatewayDropRetainedTelemetry" ->
            /\ GatewayDropRetainedTelemetry
            /\ ~replayedRetained'
      [] ev.action = "GatewayEnqueueShard" ->
            /\ GatewayEnqueueShard
      [] ev.action = "GatewayDrainOne" ->
            /\ GatewayDrainOne
      [] ev.action = "GatewayBeginShutdown" ->
            /\ GatewayBeginShutdown
            /\ gatewayState' = "DRAINING"
      [] ev.action = "GatewayDisconnect" ->
            /\ GatewayDisconnect
            /\ gatewayState' = "DISCONNECTED"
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
