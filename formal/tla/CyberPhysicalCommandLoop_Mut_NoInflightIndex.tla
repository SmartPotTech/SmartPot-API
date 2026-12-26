-------------------- MODULE CyberPhysicalCommandLoop_Mut_NoInflightIndex --------------------
\* Mutación negativa: elimina la guardia commands_one_inflight_per_actuator de Insert,
\* permitiendo dos órdenes concurrentes PENDING/SENT sobre el mismo actuador.

EXTENDS CyberPhysicalCommandLoop

UserRequestNoIndex(a, act, dur) ==
    /\ nextCmd <= MaxCmd
    /\ (act = "DEACTIVATE" => dur = 0)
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

NextMut ==
    \/ \E a \in Actuators, act \in Actions, dur \in {0, 1} : UserRequestNoIndex(a, act, dur)
    \/ \E c \in CmdIds : DispatchPublishOk(c)
    \/ TerminalIdle

SpecMut == Init /\ [][NextMut]_vars

=============================================================================
