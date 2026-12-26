-------------------- MODULE CyberPhysicalCommandLoop_Mut_NoCriticalCap --------------------
\* Mutación negativa: elimina el tope MAX_DURATION en safety::effective_duration,
\* permitiendo encendido indefinido de la bomba de agua.

EXTENDS CyberPhysicalCommandLoop

DeviceDeliverUncapped(c) ==
    /\ brokerOnline
    /\ ~watchdogTripped
    /\ c \in brokerCmds
    /\ ~HistContains(c)
    /\ LET a == dbCmdAct[c]
           act == dbCmdAction[c]
           dur == dbCmdDur[c]
           ack == [id |-> c, status |-> "EXECUTED"]
       IN
       /\ IF act = "ACTIVATE" THEN
              /\ hwOn' = [hwOn EXCEPT ![a] = TRUE]
              /\ hwOnSince' = [hwOnSince EXCEPT ![a] = clock]
              /\ hwUntil' = [hwUntil EXCEPT ![a] = IF dur > 0 THEN clock + dur ELSE -1]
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

NextMut ==
    \/ \E a \in Actuators, act \in Actions, dur \in {0, 1} : UserRequestCommand(a, act, dur)
    \/ \E c \in CmdIds : DispatchPublishOk(c)
    \/ \E c \in CmdIds : DeviceDeliverUncapped(c)
    \/ AdvanceClock
    \/ TerminalIdle

SpecMut == Init /\ [][NextMut]_vars

=============================================================================
