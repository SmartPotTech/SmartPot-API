-------------------- MODULE CyberPhysicalCommandLoop_Mut_NoLateAckReconcile --------------------
\* Mutación negativa (reproduce el bug H1 previo a la remediación en SmartPot-API/internal/commands/service.go:226):
\* Acknowledge descarta cualquier ACK EXECUTED cuando ExpireStale ya marcó la orden EXPIRED,
\* dejando el relé físico encendido mientras la base cree que el actuador está apagado.

EXTENDS CyberPhysicalCommandLoop

ApiReceiveAckMut ==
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
          ELSE
              \* Comportamiento sin reconciliación: el ACK tardío se descarta en silencio.
              UNCHANGED <<dbCmdStatus, dbCmdRefTime, dbActActive, dbActUntil>>
    /\ UNCHANGED <<clock, nextCmd, dbCmdAct, dbCmdAction, dbCmdDur,
                   brokerCmds, brokerOnline, offlineSince,
                   hwOn, hwOnSince, hwUntil, ackHist, execCount, watchdogTripped>>

NextMut ==
    \/ \E a \in Actuators, act \in Actions, dur \in {0, 1} : UserRequestCommand(a, act, dur)
    \/ \E c \in CmdIds : DispatchPublishOk(c)
    \/ \E c \in CmdIds : DeviceDeliverCommand(c)
    \/ ApiReceiveAckMut
    \/ \E c \in CmdIds : ApiExpireStale(c)
    \/ \E a \in Actuators : DeviceTimerExpire(a)
    \/ \E a \in CriticalActuators : DeviceOfflineFailsafe(a)
    \/ AdvanceClock
    \/ TerminalIdle

SpecMut == Init /\ [][NextMut]_vars

=============================================================================
