--------------------- MODULE CyberPhysicalCommandLoop_Trace ---------------------
\* Validación de trazas reales (NDJSON) emitidas por SmartPot-API y SmartPot-IoT
\* contra la máquina de estados formal de CyberPhysicalCommandLoop.

EXTENDS CyberPhysicalCommandLoop, Json, IOUtils

VARIABLE l

traceVars == <<vars, l>>

Trace == ndJsonDeserialize(IOEnv.JSON)

DbIsRunningNext(a) ==
    dbActActive'[a] \/ (dbActUntil'[a] /= -1 /\ dbActUntil'[a] > clock')

TraceInit ==
    /\ Init
    /\ l = 1

StepMatches(ev) ==
    CASE ev.action = "UserRequestCommand" ->
            /\ UserRequestCommand(ev.actuator, ev.cmdAction, ev.dur)
            /\ dbCmdStatus'[ev.cmdId] = ev.status
      [] ev.action = "AgentRequestCommand" ->
            /\ AgentRequestCommand(ev.actuator, ev.cmdAction, ev.dur)
            /\ dbCmdStatus'[ev.cmdId] = ev.status
      [] ev.action = "DispatchPublishOk" ->
            /\ DispatchPublishOk(ev.cmdId)
            /\ dbCmdStatus'[ev.cmdId] = ev.status
      [] ev.action = "DispatchPublishFail" ->
            /\ DispatchPublishFail(ev.cmdId)
            /\ dbCmdStatus'[ev.cmdId] = ev.status
      [] ev.action = "DeviceDeliverCommand" ->
            /\ DeviceDeliverCommand(ev.cmdId)
            /\ hwOn'[ev.actuator] = ev.hwOn
      [] ev.action = "DeviceDuplicateQoS1" ->
            /\ DeviceDuplicateQoS1(ev.cmdId)
            /\ hwOn'[ev.actuator] = ev.hwOn
      [] ev.action = "ApiReceiveAck" ->
            /\ ApiReceiveAck
            /\ dbCmdStatus'[ev.cmdId] = ev.status
            /\ DbIsRunningNext(ev.actuator) = ev.dbRunning
      [] ev.action = "ApiExpireStale" ->
            /\ ApiExpireStale(ev.cmdId)
            /\ dbCmdStatus'[ev.cmdId] = "EXPIRED"
      [] ev.action = "DeviceTimerExpire" ->
            /\ DeviceTimerExpire(ev.actuator)
            /\ ~hwOn'[ev.actuator]
      [] ev.action = "DeviceOfflineFailsafe" ->
            /\ DeviceOfflineFailsafe(ev.actuator)
            /\ ~hwOn'[ev.actuator]
      [] ev.action = "BrokerDisconnect" ->
            /\ BrokerDisconnect
            /\ ~brokerOnline'
      [] ev.action = "BrokerReconnect" ->
            /\ BrokerReconnect
            /\ brokerOnline'
      [] ev.action = "DeviceWatchdogReset" ->
            /\ DeviceWatchdogReset
            /\ watchdogTripped'
      [] ev.action = "AdvanceClock" ->
            /\ AdvanceClock
            /\ clock' = ev.clock
      [] OTHER -> FALSE

TraceStep ==
    /\ l <= Len(Trace)
    /\ StepMatches(Trace[l])
    /\ l' = l + 1

\* Solo se acepta el estado estable tras consumir el 100 % de los eventos de la traza.
TraceDone ==
    /\ l > Len(Trace)
    /\ UNCHANGED traceVars

TraceNext == TraceStep \/ TraceDone

TraceSpec == TraceInit /\ [][TraceNext]_traceVars

=============================================================================
