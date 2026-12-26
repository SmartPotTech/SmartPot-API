------------ MODULE MqttAuthnKeyRotationAndEviction_Mut_EarlyDisconnect ------------
\* Mutación negativa (H7): el Gateway cierra la conexión con EMQX sin esperar al drenado de shards.

EXTENDS MqttAuthnKeyRotationAndEviction

GatewayDisconnectEarly ==
    /\ gatewayState = "DRAINING"
    /\ gatewayState' = "DISCONNECTED"
    /\ UNCHANGED <<cropAlive, dbKey, cacheGen, cacheKey, workerState, workerCrop, workerKey,
                   workerGen, workerClient, workerDbOk, sessionKey, sessionAcl, evictPending,
                   deviceOnline, capsDeclared, capsStale, retainedPending,
                   replayedRetained, shardQueue>>

NextMut ==
    \/ GatewayEnqueueShard
    \/ GatewayBeginShutdown
    \/ GatewayDisconnectEarly
    \/ GatewayClosedIdle

SpecMut == Init /\ [][NextMut]_vars

=============================================================================
