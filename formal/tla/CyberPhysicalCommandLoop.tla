------------------------- MODULE CyberPhysicalCommandLoop -------------------------
\* Especificación formal del lazo ciberfísico de comandos y actuadores de SmartPot.
\* Modela:
\*   - SmartPot-API/internal/commands/service.go (Request, RequestFromAgent, Acknowledge, ExpireStale, dispatch)
\*   - SmartPot-API/internal/storage/postgres/commands.go (Insert, MarkSent, Complete, Expire, FindStaleSent)
\*   - SmartPot-DB/schema/schema.sql (commands_one_inflight_per_actuator, actuators)
\*   - SmartPot-Broker/config/emqx.conf.template (QoS 1, max_inflight, retención)
\*   - SmartPot-IoT/src/safety.rs, tasks/command.rs, tasks/supervisor.rs (effective_duration, AckHistory, failsafe, RWDT)

EXTENDS Integers, Sequences, FiniteSets, TLC

CONSTANTS
    Actuators,          \* Conjunto de actuadores del cultivo (p. ej. {"pump", "fan"})
    CriticalActuators,  \* Subconjunto crítico con riesgo físico ({"pump"})
    MaxCmd,             \* Número máximo de comandos emitidos en la corrida acotada
    MaxTime,            \* Horizonte temporal discreto
    CmdTimeout,         \* Tiempo límite antes de ExpireStale (2 min en producción)
    OfflineCutoff,      \* Corte por desconexión sin broker (300 s en safety.rs)
    MaxDuration,        \* Tope de duración crítica (3600 s en safety.rs)
    AckHistCap          \* Capacidad del búfer circular AckHistory

ASSUME CriticalActuators \subseteq Actuators
ASSUME MaxCmd >= 2 /\ MaxTime >= 3 /\ CmdTimeout >= 1 /\ OfflineCutoff >= 1 /\ MaxDuration >= 2 /\ AckHistCap >= 1

CmdIds == 1..MaxCmd
Statuses == {"NONE", "PENDING", "SENT", "EXECUTED", "FAILED", "EXPIRED"}
Actions == {"ACTIVATE", "DEACTIVATE"}

VARIABLES
    clock,              \* Reloj lógico discreto
    nextCmd,            \* Próximo identificador de comando a asignar
    dbCmdStatus,        \* Estado en tabla commands (SmartPot-DB/schema/schema.sql:128)
    dbCmdAct,           \* Actuador destino del comando
    dbCmdAction,        \* Acción ACTIVATE / DEACTIVATE
    dbCmdDur,           \* Duración solicitada (0 = indefinida / NULL)
    dbCmdRefTime,       \* COALESCE(sent_at, created_at) mientras está en vuelo (-1 en terminal)
    dbActActive,        \* actuators.active en PostgreSQL
    dbActUntil,         \* actuators.running_until en PostgreSQL (-1 = NULL)
    brokerCmds,         \* Comandos QoS 1 pendientes de entrega/reentrega en EMQX
    brokerAcks,         \* Cola FIFO de ACK QoS 1 por cultivo (Gateway.shardFor, gateway.go:39)
    brokerOnline,       \* Conectividad del dispositivo con EMQX (BROKER_ONLINE)
    offlineSince,       \* Instante desde el que el dispositivo perdió el broker (-1 = en línea)
    hwOn,               \* Estado físico real del relé GPIO en ESP32
    hwOnSince,          \* Instante de encendido físico (-1 = apagado)
    hwUntil,            \* Apagado programado en firmware (-1 = sin temporizador)
    ackHist,            \* Búfer circular AckHistory en SmartPot-IoT/src/tasks/command.rs:77
    execCount,          \* Número de veces que el GPIO ejecutó cada comando (para deduplicación H3)
    watchdogTripped     \* Indica disparo del RWDT / pánico con force_actuators_off

vars == <<
    clock, nextCmd, dbCmdStatus, dbCmdAct, dbCmdAction, dbCmdDur,
    dbCmdRefTime, dbActActive, dbActUntil, brokerCmds, brokerAcks,
    brokerOnline, offlineSince, hwOn, hwOnSince, hwUntil, ackHist,
    execCount, watchdogTripped
>>

-----------------------------------------------------------------------------
\* Funciones auxiliares
-----------------------------------------------------------------------------

Min(a, b) == IF a < b THEN a ELSE b

\* SmartPot-API/internal/actuators/model.go:97 (Actuator.IsRunning)
DbIsRunning(a) ==
    dbActActive[a] \/ (dbActUntil[a] /= -1 /\ dbActUntil[a] > clock)

\* SmartPot-API/internal/storage/postgres/commands.go:191 (ExistsInFlight)
InFlightFor(a) ==
    {c \in CmdIds : dbCmdAct[c] = a /\ dbCmdStatus[c] \in {"PENDING", "SENT"}}

HasInFlight(a) == InFlightFor(a) /= {}

\* SmartPot-IoT/src/safety.rs:58 (effective_duration)
EffectiveDuration(a, dur) ==
    IF dur > 0 THEN dur
    ELSE IF a \in CriticalActuators THEN MaxDuration
    ELSE 0

\* SmartPot-IoT/src/safety.rs:69 (failsafe_due)
FailsafeDue(a) ==
    /\ a \in CriticalActuators
    /\ hwOn[a]
    /\ ~brokerOnline
    /\ offlineSince /= -1
    /\ hwOnSince[a] /= -1
    /\ Min(clock - offlineSince, clock - hwOnSince[a]) >= OfflineCutoff

TimerDue(a) ==
    /\ hwOn[a]
    /\ hwUntil[a] /= -1
    /\ clock >= hwUntil[a]

\* Búsqueda en AckHistory (SmartPot-IoT/src/tasks/command.rs:90)
HistContains(cid) ==
    \E i \in 1..Len(ackHist) : ackHist[i].id = cid

HistGet(cid) ==
    LET idx == CHOOSE i \in 1..Len(ackHist) : ackHist[i].id = cid
    IN ackHist[idx]

\* Inserción circular en AckHistory (SmartPot-IoT/src/tasks/command.rs:97)
HistPush(hist, entry) ==
    IF Len(hist) < AckHistCap
    THEN Append(hist, entry)
    ELSE Append(Tail(hist), entry)

HasPendingExecAck(a) ==
    \E i \in 1..Len(brokerAcks) :
        brokerAcks[i].status = "EXECUTED" /\ dbCmdAct[brokerAcks[i].id] = a /\ dbCmdAction[brokerAcks[i].id] = "ACTIVATE"

\* Actualiza el estado del actuador en PostgreSQL alineado con el tope físico crítico
\* (SmartPot-API/internal/commands/service.go:234-241 endurecido para H1 y H2).
ReconcileActuatorState(a, action, dur, now) ==
    LET effDur == EffectiveDuration(a, dur)
    IN IF action = "ACTIVATE" THEN
           IF effDur > 0 THEN
               [active |-> FALSE, until |-> now + effDur]
           ELSE
               [active |-> TRUE, until |-> -1]
       ELSE
           [active |-> FALSE, until |-> -1]

-----------------------------------------------------------------------------
\* Estado inicial
-----------------------------------------------------------------------------

Init ==
    /\ clock = 0
    /\ nextCmd = 1
    /\ dbCmdStatus = [c \in CmdIds |-> "NONE"]
    /\ dbCmdAct = [c \in CmdIds |-> CHOOSE a \in Actuators : TRUE]
    /\ dbCmdAction = [c \in CmdIds |-> "ACTIVATE"]
    /\ dbCmdDur = [c \in CmdIds |-> 0]
    /\ dbCmdRefTime = [c \in CmdIds |-> -1]
    /\ dbActActive = [a \in Actuators |-> FALSE]
    /\ dbActUntil = [a \in Actuators |-> -1]
    /\ brokerCmds = {}
    /\ brokerAcks = <<>>
    /\ brokerOnline = TRUE
    /\ offlineSince = -1
    /\ hwOn = [a \in Actuators |-> FALSE]
    /\ hwOnSince = [a \in Actuators |-> -1]
    /\ hwUntil = [a \in Actuators |-> -1]
    /\ ackHist = <<>>
    /\ execCount = [c \in CmdIds |-> 0]
    /\ watchdogTripped = FALSE

-----------------------------------------------------------------------------
\* Acciones de SmartPot-API y SmartPot-DB
-----------------------------------------------------------------------------

\* SmartPot-API/internal/commands/service.go:69-99 (Request) y storage/postgres/commands.go:75-87 (Insert)
UserRequestCommand(a, act, dur) ==
    /\ clock <= 1
    /\ nextCmd <= MaxCmd
    /\ ~HasInFlight(a)
    /\ (act = "DEACTIVATE" => dur = 0)
    \* SmartPot-API/internal/commands/service.go:309-318 (unchanged)
    /\ ~(act = "DEACTIVATE" /\ ~DbIsRunning(a))
    /\ ~(act = "ACTIVATE" /\ dur = 0 /\ dbActActive[a])
    /\ LET c == nextCmd IN
       /\ nextCmd' = nextCmd + 1
       /\ dbCmdStatus' = [dbCmdStatus EXCEPT ![c] = "PENDING"]
       /\ dbCmdAct' = [dbCmdAct EXCEPT ![c] = a]
       /\ dbCmdAction' = [dbCmdAction EXCEPT ![c] = act]
       /\ dbCmdDur' = [dbCmdDur EXCEPT ![c] = dur]
       /\ dbCmdRefTime' = [dbCmdRefTime EXCEPT ![c] = clock]
    /\ UNCHANGED <<clock, dbActActive, dbActUntil,
                   brokerCmds, brokerAcks, brokerOnline, offlineSince,
                   hwOn, hwOnSince, hwUntil, ackHist, execCount, watchdogTripped>>

\* SmartPot-API/internal/commands/service.go:103-127 (RequestFromAgent endurecido:
\* DEACTIVATE exige running=TRUE; ACTIVATE exige running=FALSE).
AgentRequestCommand(a, act, dur) ==
    /\ clock <= 1
    /\ nextCmd <= MaxCmd
    /\ ~HasInFlight(a)
    /\ (act = "DEACTIVATE" => dur = 0)
    /\ ((act = "DEACTIVATE") = DbIsRunning(a))
    /\ LET c == nextCmd IN
       /\ nextCmd' = nextCmd + 1
       /\ dbCmdStatus' = [dbCmdStatus EXCEPT ![c] = "PENDING"]
       /\ dbCmdAct' = [dbCmdAct EXCEPT ![c] = a]
       /\ dbCmdAction' = [dbCmdAction EXCEPT ![c] = act]
       /\ dbCmdDur' = [dbCmdDur EXCEPT ![c] = dur]
       /\ dbCmdRefTime' = [dbCmdRefTime EXCEPT ![c] = clock]
    /\ UNCHANGED <<clock, dbActActive, dbActUntil,
                   brokerCmds, brokerAcks, brokerOnline, offlineSince,
                   hwOn, hwOnSince, hwUntil, ackHist, execCount, watchdogTripped>>

\* SmartPot-API/internal/commands/service.go:349-364 (dispatch -> PublishCommand ok -> MarkSent)
DispatchPublishOk(c) ==
    /\ dbCmdStatus[c] = "PENDING"
    /\ clock = dbCmdRefTime[c]
    /\ dbCmdStatus' = [dbCmdStatus EXCEPT ![c] = "SENT"]
    /\ dbCmdRefTime' = [dbCmdRefTime EXCEPT ![c] = clock]
    /\ brokerCmds' = brokerCmds \cup {c}
    /\ UNCHANGED <<clock, nextCmd, dbCmdAct, dbCmdAction, dbCmdDur,
                   dbActActive, dbActUntil, brokerAcks, brokerOnline, offlineSince,
                   hwOn, hwOnSince, hwUntil, ackHist, execCount, watchdogTripped>>

\* SmartPot-API/internal/commands/service.go:365-374 (dispatch -> PublishCommand fail -> Complete FAILED)
DispatchPublishFail(c) ==
    /\ dbCmdStatus[c] = "PENDING"
    /\ dbCmdStatus' = [dbCmdStatus EXCEPT ![c] = "FAILED"]
    /\ dbCmdRefTime' = [dbCmdRefTime EXCEPT ![c] = -1]
    /\ UNCHANGED <<clock, nextCmd, dbCmdAct, dbCmdAction, dbCmdDur,
                   dbActActive, dbActUntil, brokerCmds, brokerAcks, brokerOnline,
                   offlineSince, hwOn, hwOnSince, hwUntil, ackHist, execCount, watchdogTripped>>

\* SmartPot-API/internal/commands/service.go:207-244 (Acknowledge) y postgres/commands.go:108-121 (Complete).
\* Los ACK de un cultivo llegan en orden FIFO por el shard dedicado de Gateway (gateway.go:39).
\* Un ACK EXECUTED tardío sobre un ACTIVATE EXPIRED reconcilia siempre el actuador (H1); un
\* DEACTIVATE EXPIRED duplicado nunca apaga en base un actuador que volvió a encenderse.
ApiReceiveAck ==
    /\ Len(brokerAcks) > 0
    /\ LET msg == Head(brokerAcks)
           c == msg.id
           a == dbCmdAct[c]
           st == dbCmdStatus[c]
           nextState == ReconcileActuatorState(a, dbCmdAction[c], dbCmdDur[c], clock)
       IN
       /\ brokerAcks' = Tail(brokerAcks)
       /\ IF st \in {"PENDING", "SENT"} THEN
              /\ dbCmdStatus' = [dbCmdStatus EXCEPT ![c] = msg.status]
              /\ dbCmdRefTime' = [dbCmdRefTime EXCEPT ![c] = -1]
              /\ IF msg.status = "EXECUTED" THEN
                     /\ dbActActive' = [dbActActive EXCEPT ![a] = nextState.active]
                     /\ dbActUntil' = [dbActUntil EXCEPT ![a] = nextState.until]
                 ELSE
                     UNCHANGED <<dbActActive, dbActUntil>>
          ELSE IF st = "EXPIRED" /\ msg.status = "EXECUTED" /\ dbCmdAction[c] = "ACTIVATE" THEN
              \* La orden sigue EXPIRED (inmutable), pero la base reconcilia de forma monótona
              \* que el relé quedó encendido (H1) sin acortar una activación posterior más larga.
              /\ UNCHANGED <<dbCmdStatus, dbCmdRefTime>>
              /\ IF nextState.active THEN
                     /\ dbActActive' = [dbActActive EXCEPT ![a] = TRUE]
                     /\ dbActUntil' = [dbActUntil EXCEPT ![a] = -1]
                 ELSE IF ~dbActActive[a] /\ nextState.until > dbActUntil[a] THEN
                     /\ dbActActive' = [dbActActive EXCEPT ![a] = FALSE]
                     /\ dbActUntil' = [dbActUntil EXCEPT ![a] = nextState.until]
                 ELSE
                     UNCHANGED <<dbActActive, dbActUntil>>
          ELSE
              UNCHANGED <<dbCmdStatus, dbCmdRefTime, dbActActive, dbActUntil>>
    /\ UNCHANGED <<clock, nextCmd, dbCmdAct, dbCmdAction, dbCmdDur,
                   brokerCmds, brokerOnline, offlineSince,
                   hwOn, hwOnSince, hwUntil, ackHist, execCount, watchdogTripped>>

\* SmartPot-API/internal/commands/service.go:268-286 (ExpireStale) y postgres/commands.go:184-188 (FindStaleSent)
ApiExpireStale(c) ==
    /\ dbCmdStatus[c] \in {"PENDING", "SENT"}
    /\ dbCmdRefTime[c] /= -1
    /\ clock - dbCmdRefTime[c] >= CmdTimeout
    /\ dbCmdStatus' = [dbCmdStatus EXCEPT ![c] = "EXPIRED"]
    /\ dbCmdRefTime' = [dbCmdRefTime EXCEPT ![c] = -1]
    /\ UNCHANGED <<clock, nextCmd, dbCmdAct, dbCmdAction, dbCmdDur,
                   dbActActive, dbActUntil, brokerCmds, brokerAcks, brokerOnline,
                   offlineSince, hwOn, hwOnSince, hwUntil, ackHist, execCount, watchdogTripped>>

-----------------------------------------------------------------------------
\* Acciones de EMQX y SmartPot-IoT (firmware ESP32)
-----------------------------------------------------------------------------

\* SmartPot-IoT/src/tasks/command.rs:189-214 (recepción QoS 1, deduplicación AckHistory y ejecución GPIO)
DeviceDeliverCommand(c) ==
    /\ clock <= MaxTime - EffectiveDuration(dbCmdAct[c], dbCmdDur[c])
    /\ brokerOnline
    /\ ~watchdogTripped
    /\ c \in brokerCmds
    /\ Len(brokerAcks) < MaxCmd + 1
    /\ IF HistContains(c) THEN
           \* Reentrega QoS 1 dentro de AckHistory: repite el ACK sin re-accionar el GPIO.
           /\ brokerAcks' = Append(brokerAcks, HistGet(c))
           /\ brokerCmds' = brokerCmds \ {c}
           /\ UNCHANGED <<hwOn, hwOnSince, hwUntil, ackHist, execCount>>
       ELSE
           LET a == dbCmdAct[c]
               act == dbCmdAction[c]
               effDur == EffectiveDuration(a, dbCmdDur[c])
               ack == [id |-> c, status |-> "EXECUTED"]
           IN
           /\ IF act = "ACTIVATE" THEN
                  /\ hwOn' = [hwOn EXCEPT ![a] = TRUE]
                  /\ hwOnSince' = [hwOnSince EXCEPT ![a] = IF a \in CriticalActuators THEN clock ELSE -1]
                  /\ hwUntil' = [hwUntil EXCEPT ![a] = IF effDur > 0 THEN clock + effDur ELSE -1]
              ELSE
                  /\ hwOn' = [hwOn EXCEPT ![a] = FALSE]
                  /\ hwOnSince' = [hwOnSince EXCEPT ![a] = -1]
                  /\ hwUntil' = [hwUntil EXCEPT ![a] = -1]
           /\ ackHist' = HistPush(ackHist, ack)
           /\ execCount' = [execCount EXCEPT ![c] = @ + 1]
           /\ brokerAcks' = Append(brokerAcks, ack)
           /\ brokerCmds' = brokerCmds \ {c}
    /\ UNCHANGED <<clock, nextCmd, dbCmdStatus, dbCmdAct, dbCmdAction, dbCmdDur,
                   dbCmdRefTime, dbActActive, dbActUntil,
                   brokerOnline, offlineSince, watchdogTripped>>

\* Reentrega QoS 1 antes de PUBACK (el comando permanece en brokerCmds mientras ya está en AckHistory)
DeviceDuplicateQoS1(c) ==
    /\ clock <= 1
    /\ clock <= MaxTime - EffectiveDuration(dbCmdAct[c], dbCmdDur[c])
    /\ brokerOnline
    /\ ~watchdogTripped
    /\ c \in brokerCmds
    /\ ~HistContains(c)
    /\ \A k \in CmdIds : ~(k \in brokerCmds /\ HistContains(k))
    /\ Len(brokerAcks) < MaxCmd
    /\ LET a == dbCmdAct[c]
           act == dbCmdAction[c]
           effDur == EffectiveDuration(a, dbCmdDur[c])
           ack == [id |-> c, status |-> "EXECUTED"]
       IN
       /\ IF act = "ACTIVATE" THEN
              /\ hwOn' = [hwOn EXCEPT ![a] = TRUE]
              /\ hwOnSince' = [hwOnSince EXCEPT ![a] = IF a \in CriticalActuators THEN clock ELSE -1]
              /\ hwUntil' = [hwUntil EXCEPT ![a] = IF effDur > 0 THEN clock + effDur ELSE -1]
          ELSE
              /\ hwOn' = [hwOn EXCEPT ![a] = FALSE]
              /\ hwOnSince' = [hwOnSince EXCEPT ![a] = -1]
              /\ hwUntil' = [hwUntil EXCEPT ![a] = -1]
       /\ ackHist' = HistPush(ackHist, ack)
       /\ execCount' = [execCount EXCEPT ![c] = @ + 1]
       /\ brokerAcks' = Append(brokerAcks, ack)
       /\ UNCHANGED brokerCmds
    /\ UNCHANGED <<clock, nextCmd, dbCmdStatus, dbCmdAct, dbCmdAction, dbCmdDur,
                   dbCmdRefTime, dbActActive, dbActUntil,
                   brokerOnline, offlineSince, watchdogTripped>>

\* SmartPot-IoT/src/tasks/command.rs:235-239 (apagado por vencimiento del temporizador)
DeviceTimerExpire(a) ==
    /\ TimerDue(a)
    /\ hwOn' = [hwOn EXCEPT ![a] = FALSE]
    /\ hwOnSince' = [hwOnSince EXCEPT ![a] = -1]
    /\ hwUntil' = [hwUntil EXCEPT ![a] = -1]
    /\ UNCHANGED <<clock, nextCmd, dbCmdStatus, dbCmdAct, dbCmdAction, dbCmdDur,
                   dbCmdRefTime, dbActActive, dbActUntil,
                   brokerCmds, brokerAcks, brokerOnline, offlineSince,
                   ackHist, execCount, watchdogTripped>>

\* SmartPot-IoT/src/tasks/command.rs:241-251 y safety.rs:69-83 (failsafe sin broker)
DeviceOfflineFailsafe(a) ==
    /\ FailsafeDue(a)
    /\ hwOn' = [hwOn EXCEPT ![a] = FALSE]
    /\ hwOnSince' = [hwOnSince EXCEPT ![a] = -1]
    /\ hwUntil' = [hwUntil EXCEPT ![a] = -1]
    /\ UNCHANGED <<clock, nextCmd, dbCmdStatus, dbCmdAct, dbCmdAction, dbCmdDur,
                   dbCmdRefTime, dbActActive, dbActUntil,
                   brokerCmds, brokerAcks, brokerOnline, offlineSince,
                   ackHist, execCount, watchdogTripped>>

\* Caída de red / LWT hacia EMQX (SmartPot-IoT/src/tasks/command.rs:219-225)
BrokerDisconnect ==
    /\ clock < MaxTime
    /\ brokerOnline
    /\ ~watchdogTripped
    /\ \E a \in CriticalActuators : hwOn[a]
    /\ brokerOnline' = FALSE
    /\ offlineSince' = clock
    /\ UNCHANGED <<clock, nextCmd, dbCmdStatus, dbCmdAct, dbCmdAction, dbCmdDur,
                   dbCmdRefTime, dbActActive, dbActUntil,
                   brokerCmds, brokerAcks, hwOn, hwOnSince,
                   hwUntil, ackHist, execCount, watchdogTripped>>

\* Reconexión al broker (sin oscilación en el mismo instante de desconexión)
BrokerReconnect ==
    /\ ~brokerOnline
    /\ (clock > offlineSince \/ watchdogTripped)
    /\ brokerOnline' = TRUE
    /\ offlineSince' = -1
    /\ watchdogTripped' = FALSE
    /\ UNCHANGED <<clock, nextCmd, dbCmdStatus, dbCmdAct, dbCmdAction, dbCmdDur,
                   dbCmdRefTime, dbActActive, dbActUntil,
                   brokerCmds, brokerAcks, hwOn, hwOnSince,
                   hwUntil, ackHist, execCount>>

\* SmartPot-IoT/src/tasks/supervisor.rs:85-90 y safety.rs:94-105 (force_actuators_off + reset)
DeviceWatchdogReset ==
    /\ clock <= 1
    /\ ~watchdogTripped
    /\ \E a \in Actuators : hwOn[a]
    /\ watchdogTripped' = TRUE
    /\ brokerOnline' = FALSE
    /\ offlineSince' = clock
    /\ hwOn' = [a \in Actuators |-> FALSE]
    /\ hwOnSince' = [a \in Actuators |-> -1]
    /\ hwUntil' = [a \in Actuators |-> -1]
    /\ ackHist' = <<>>
    /\ brokerCmds' = {}
    /\ UNCHANGED <<clock, nextCmd, dbCmdStatus, dbCmdAct, dbCmdAction, dbCmdDur,
                   dbCmdRefTime, dbActActive, dbActUntil, brokerAcks, execCount>>

\* Avance del reloj lógico: el tick de 250 ms del firmware procesa temporizadores y failsafe antes de avanzar.
AdvanceClock ==
    /\ clock < MaxTime
    /\ \A a \in Actuators : ~TimerDue(a) /\ ~FailsafeDue(a)
    /\ clock' = clock + 1
    /\ dbActUntil' = [a \in Actuators |-> IF dbActUntil[a] <= clock + 1 THEN -1 ELSE dbActUntil[a]]
    /\ UNCHANGED <<nextCmd, dbCmdStatus, dbCmdAct, dbCmdAction, dbCmdDur,
                   dbCmdRefTime, dbActActive,
                   brokerCmds, brokerAcks, brokerOnline, offlineSince,
                   hwOn, hwOnSince, hwUntil, ackHist, execCount, watchdogTripped>>

\* Estado estable al alcanzar el horizonte temporal con todo resuelto y actuadores críticos apagados.
TerminalIdle ==
    /\ clock = MaxTime
    /\ \A c \in CmdIds : dbCmdStatus[c] \notin {"PENDING", "SENT"}
    /\ Len(brokerAcks) = 0
    /\ \A a \in CriticalActuators : ~hwOn[a]
    /\ UNCHANGED vars

-----------------------------------------------------------------------------
\* Relación de transición y equidad
-----------------------------------------------------------------------------

Next ==
    \/ \E a \in Actuators, act \in Actions, dur \in {0, 1} : UserRequestCommand(a, act, dur)
    \/ \E a \in Actuators, act \in Actions, dur \in {0, 1} : AgentRequestCommand(a, act, dur)
    \/ \E c \in CmdIds : DispatchPublishOk(c)
    \/ \E c \in CmdIds : DispatchPublishFail(c)
    \/ \E c \in CmdIds : DeviceDeliverCommand(c)
    \/ \E c \in CmdIds : DeviceDuplicateQoS1(c)
    \/ ApiReceiveAck
    \/ \E c \in CmdIds : ApiExpireStale(c)
    \/ \E a \in Actuators : DeviceTimerExpire(a)
    \/ \E a \in CriticalActuators : DeviceOfflineFailsafe(a)
    \/ BrokerDisconnect
    \/ BrokerReconnect
    \/ DeviceWatchdogReset
    \/ AdvanceClock
    \/ TerminalIdle

Fairness ==
    /\ \A c \in CmdIds : WF_vars(DispatchPublishOk(c) \/ DispatchPublishFail(c) \/ ApiExpireStale(c))
    /\ \A a \in Actuators : WF_vars(DeviceTimerExpire(a))
    /\ \A a \in CriticalActuators : WF_vars(DeviceOfflineFailsafe(a))
    /\ WF_vars(ApiReceiveAck)
    /\ WF_vars(AdvanceClock)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Invariantes de seguridad y propiedades temporales
-----------------------------------------------------------------------------

TypeOK ==
    /\ clock \in 0..MaxTime
    /\ nextCmd \in 1..(MaxCmd + 1)
    /\ dbCmdStatus \in [CmdIds -> Statuses]
    /\ dbCmdAct \in [CmdIds -> Actuators]
    /\ dbCmdAction \in [CmdIds -> Actions]
    /\ dbCmdDur \in [CmdIds -> 0..MaxDuration]
    /\ dbActActive \in [Actuators -> BOOLEAN]
    /\ brokerOnline \in BOOLEAN
    /\ hwOn \in [Actuators -> BOOLEAN]
    /\ Len(ackHist) <= AckHistCap
    /\ watchdogTripped \in BOOLEAN

\* Índice parcial commands_one_inflight_per_actuator (SmartPot-DB/schema/schema.sql:151)
OneInFlightPerActuator ==
    \A a \in Actuators : Cardinality(InFlightFor(a)) <= 1

\* Los estados terminales son inmutables (propiedad de acción)
TerminalCommandImmutable ==
    [][\A c \in CmdIds :
        dbCmdStatus[c] \in {"EXECUTED", "FAILED", "EXPIRED"} =>
            dbCmdStatus'[c] = dbCmdStatus[c]]_vars

\* Los actuadores críticos (bomba y humidificador) nunca operan sin cota temporal ni más allá del failsafe.
CriticalActuatorBoundedDuration ==
    \A a \in CriticalActuators :
        hwOn[a] =>
            /\ hwUntil[a] /= -1
            /\ hwUntil[a] - hwOnSince[a] <= MaxDuration
            /\ clock <= hwUntil[a]
            /\ (~brokerOnline => Min(clock - offlineSince, clock - hwOnSince[a]) <= OfflineCutoff)

\* Al dispararse el watchdog o pánico, todas las salidas físicas quedan apagadas.
WatchdogAndPanicFailSafe ==
    watchdogTripped => \A a \in Actuators : ~hwOn[a]

\* H1/H2: Si un relé físico está encendido (sin estar ya vencido por temporizador local ni failsafe)
\* y ya no hay ACK ni orden en vuelo, la base sabe que está corriendo para que un DEACTIVATE de
\* emergencia nunca quede bloqueado por 409 Conflict.
NoSilentCyberPhysicalDivergence ==
    \A a \in Actuators :
        (hwOn[a] /\ ~TimerDue(a) /\ ~FailsafeDue(a)) =>
            (DbIsRunning(a) \/ HasInFlight(a) \/ HasPendingExecAck(a))

\* H3: Cuando AckHistory cubre la ventana de comandos emitidos, ningún comando se ejecuta dos veces en GPIO.
NoDuplicateActivationBeyondDedup ==
    \A c \in CmdIds : execCount[c] <= 1

\* H4: Toda orden en vuelo (PENDING o SENT) alcanza eventualmente un estado terminal.
EveryInFlightCommandResolves ==
    \A c \in CmdIds :
        (dbCmdStatus[c] \in {"PENDING", "SENT"}) ~>
            (dbCmdStatus[c] \in {"EXECUTED", "FAILED", "EXPIRED"})

\* Todo actuador crítico encendido eventualmente se apaga (por comando, temporizador, failsafe o watchdog).
CriticalActuatorEventuallyTurnsOff ==
    \A a \in CriticalActuators : hwOn[a] ~> ~hwOn[a]

=============================================================================
