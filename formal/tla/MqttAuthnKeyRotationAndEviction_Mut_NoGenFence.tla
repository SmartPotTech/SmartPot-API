-------------- MODULE MqttAuthnKeyRotationAndEviction_Mut_NoGenFence --------------
\* Mutación negativa (reproduce el bug H5 real en SmartPot-API/internal/mqtt/authn.go:124-156):
\* sin barrera de generación, un worker lento que leyó la clave vieja de PostgreSQL
\* antes de RotateDeviceKey repuebla Valkey con la clave revocada.

EXTENDS MqttAuthnKeyRotationAndEviction

\* AuthnFinishDbLookup escribe en la caché fija sin comprobar si cacheGen cambió durante la consulta.
AuthnFinishNoFence(w) ==
    /\ workerState[w] = "READ_DB"
    /\ LET c == workerCrop[w]
           k == workerKey[w]
           cl == workerClient[w]
       IN
       /\ workerState' = [workerState EXCEPT ![w] = "IDLE"]
       /\ IF workerDbOk[w] THEN
              /\ cacheKey' = [cacheKey EXCEPT ![c] = k]
              /\ sessionKey' = [sessionKey EXCEPT ![<<c, cl>>] = k]
              /\ sessionAcl' = [sessionAcl EXCEPT ![<<c, cl>>] = c]
          ELSE
              /\ UNCHANGED <<cacheKey, sessionKey, sessionAcl>>
    /\ UNCHANGED <<cropAlive, dbKey, cacheGen, workerCrop, workerKey, workerGen,
                   workerClient, workerDbOk, evictPending, deviceOnline,
                   capsDeclared, capsStale, retainedPending, replayedRetained,
                   gatewayState, shardQueue>>

NextMut ==
    \/ \E w \in Workers, c \in Crops, cl \in ClientKinds, k \in Keys : AuthnCacheHit(w, c, cl, k)
    \/ \E w \in Workers, c \in Crops, cl \in ClientKinds, k \in Keys : AuthnStartDbLookup(w, c, cl, k)
    \/ \E w \in Workers : AuthnFinishNoFence(w)
    \/ RotateDeviceKey
    \/ \E c \in Crops : EmqxPaginatedKick(c)
    \/ GatewayClosedIdle

SpecMut == Init /\ [][NextMut]_vars

=============================================================================
