------------ MODULE MqttAuthnKeyRotationAndEviction_Mut_NoKickPagination ------------
\* Mutación negativa (H6): el kick en EMQX solo recorre la primera página (expulsa sesiones "real"
\* pero deja vivas las sesiones "sim" de la segunda página).

EXTENDS MqttAuthnKeyRotationAndEviction

EmqxSinglePageKick(c) ==
    /\ c \in evictPending
    /\ sessionKey' = [slot \in SessionSlots |->
           IF slot[1] = c /\ slot[2] = "real" /\ (~cropAlive[c] \/ sessionKey[slot] /= dbKey[c])
           THEN "NONE"
           ELSE sessionKey[slot]]
    /\ evictPending' = evictPending \ {c}
    /\ UNCHANGED <<cropAlive, dbKey, cacheGen, cacheKey, workerState, workerCrop, workerKey,
                   workerGen, workerClient, workerDbOk, sessionAcl, deviceOnline,
                   capsDeclared, capsStale, retainedPending, replayedRetained,
                   gatewayState, shardQueue>>

NextMut ==
    \/ \E w \in Workers, c \in Crops, cl \in ClientKinds, k \in Keys : AuthnStartDbLookup(w, c, cl, k)
    \/ \E w \in Workers : AuthnFinishDbLookup(w)
    \/ DeleteCrop
    \/ \E c \in Crops : EmqxSinglePageKick(c)
    \/ GatewayClosedIdle

SpecMut == Init /\ [][NextMut]_vars

=============================================================================
