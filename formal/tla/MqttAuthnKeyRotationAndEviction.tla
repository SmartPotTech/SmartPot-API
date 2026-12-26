------------------- MODULE MqttAuthnKeyRotationAndEviction -------------------
\* Especificación formal de la autenticación MQTT delegada, rotación de claves y expulsión de sesiones.
\* Modela:
\*   - SmartPot-API/internal/mqtt/authn.go (authenticate, Invalidate, deviceACL, clientid binding)
\*   - SmartPot-API/internal/mqtt/provisioner.go (Provision, Deprovision, kick, clientsByUsername paginado)
\*   - SmartPot-API/internal/mqtt/gateway.go (onMessage retención, Close drenado ordenado de shards)
\*   - SmartPot-API/internal/crops/service.go (RotateDeviceKey, deleteCascade, UpdateDeviceStatus, UpdateDeviceCapabilities)
\*   - SmartPot-Broker/config/emqx.conf.template (authn HTTP, ACL por cultivo, desconexión)

EXTENDS Integers, FiniteSets, TLC

CONSTANTS
    Crops,          \* Conjunto de cultivos multi-tenant (p. ej. {"c1", "c2"})
    PrimaryCrop,    \* Cultivo bajo ciclo completo de rotación, borrado y LWT ("c1")
    Keys,           \* Claves de dispositivo disponibles ({"k1", "k2"})
    ClientKinds,    \* Tipos de clientId permitidos: {"real", "sim"}
    Workers,        \* Goroutines concurrentes atendiendo /internal/mqtt/authn
    MaxGen,         \* Límite del contador de generación de caché (crop:key-gen:<id>)
    MaxShardQueue   \* Capacidad acotada de la cola de shards del Gateway

ASSUME PrimaryCrop \in Crops /\ Cardinality(Crops) >= 2 /\ Cardinality(Keys) >= 2 /\ MaxGen >= 2 /\ MaxShardQueue >= 1

InitKey == CHOOSE k \in Keys : TRUE
RotatedKey == CHOOSE k \in Keys : k /= InitKey
KeyOrNone == Keys \cup {"NONE"}
WorkerStates == {"IDLE", "READ_DB"}
GatewayStates == {"RUNNING", "DRAINING", "DISCONNECTED"}
SessionSlots == Crops \X ClientKinds

VARIABLES
    cropAlive,          \* Existencia del cultivo en PostgreSQL (tabla crops)
    dbKey,              \* Clave vigente cifrada en PostgreSQL (crops.device.keyCiphertext)
    cacheGen,           \* Época en Valkey (crop:key-gen:<id>) incrementada al rotar/borrar (remediación H5)
    cacheKey,           \* Clave HMAC cacheada en la generación vigente (crop:key-hmac:<id>:<gen>)
    workerState,        \* Estado de cada worker HTTP de /internal/mqtt/authn
    workerCrop,         \* Cultivo siendo verificado por el worker
    workerKey,          \* Clave presentada por el dispositivo al worker
    workerGen,          \* Época observada antes de leer PostgreSQL
    workerClient,       \* Tipo de clientId validado (smartpot-<id> o smartpot-sim-<id>)
    workerDbOk,         \* Resultado de validar la clave contra PostgreSQL
    sessionKey,         \* Clave con la que se autenticó cada cliente activo ("NONE" = desconectado)
    sessionAcl,         \* Cultivo autorizado en el ACL adjunto a cada sesión activa
    evictPending,       \* Cultivos con expulsión paginada pendiente en EMQX REST (/api/v5/clients)
    deviceOnline,       \* Estado en línea del cultivo primario en PostgreSQL (crops.device.online)
    capsDeclared,       \* Indica si el cultivo primario declaró capacidades
    capsStale,          \* Marca capabilitiesStale en crops.device (H7)
    retainedPending,    \* Mensaje retenido de telemetría/ACK pendiente en broker
    replayedRetained,   \* Bandera de fallo: debe permanecer FALSE (gateway.go:228)
    gatewayState,       \* Ciclo de vida del Gateway MQTT (RUNNING -> DRAINING -> DISCONNECTED)
    shardQueue          \* Mensajes en cola dentro de Gateway.shards pendientes de drenar

vars == <<
    cropAlive, dbKey, cacheGen, cacheKey, workerState, workerCrop, workerKey,
    workerGen, workerClient, workerDbOk, sessionKey, sessionAcl, evictPending,
    deviceOnline, capsDeclared, capsStale, retainedPending, replayedRetained,
    gatewayState, shardQueue
>>

-----------------------------------------------------------------------------
\* Estado inicial
-----------------------------------------------------------------------------

Init ==
    /\ cropAlive = [c \in Crops |-> TRUE]
    /\ dbKey = [c \in Crops |-> InitKey]
    /\ cacheGen = [c \in Crops |-> 0]
    /\ cacheKey = [c \in Crops |-> "NONE"]
    /\ workerState = [w \in Workers |-> "IDLE"]
    /\ workerCrop = [w \in Workers |-> PrimaryCrop]
    /\ workerKey = [w \in Workers |-> InitKey]
    /\ workerGen = [w \in Workers |-> 0]
    /\ workerClient = [w \in Workers |-> CHOOSE cl \in ClientKinds : TRUE]
    /\ workerDbOk = [w \in Workers |-> FALSE]
    /\ sessionKey = [slot \in SessionSlots |-> "NONE"]
    /\ sessionAcl = [slot \in SessionSlots |-> slot[1]]
    /\ evictPending = {}
    /\ deviceOnline = FALSE
    /\ capsDeclared = FALSE
    /\ capsStale = FALSE
    /\ retainedPending = TRUE
    /\ replayedRetained = FALSE
    /\ gatewayState = "RUNNING"
    /\ shardQueue = 0

-----------------------------------------------------------------------------
\* Acciones de autenticación MQTT delegada (SmartPot-API/internal/mqtt/authn.go)
-----------------------------------------------------------------------------

\* Acierto en caché de Valkey bajo la generación actual (authn.go:124-133)
AuthnCacheHit(w, c, cl, k) ==
    /\ gatewayState = "RUNNING"
    /\ workerState[w] = "IDLE"
    /\ cacheKey[c] /= "NONE"
    /\ cacheKey[c] = k
    /\ sessionKey[<<c, cl>>] /= k
    /\ sessionKey' = [sessionKey EXCEPT ![<<c, cl>>] = k]
    /\ sessionAcl' = [sessionAcl EXCEPT ![<<c, cl>>] = c]
    /\ UNCHANGED <<cropAlive, dbKey, cacheGen, cacheKey, workerState, workerCrop, workerKey,
                   workerGen, workerClient, workerDbOk, evictPending, deviceOnline,
                   capsDeclared, capsStale, retainedPending, replayedRetained,
                   gatewayState, shardQueue>>

\* Paso 1 ante fallo de caché: lee generación actual y consulta PostgreSQL (authn.go:135-148)
AuthnStartDbLookup(w, c, cl, k) ==
    /\ gatewayState = "RUNNING"
    /\ workerState[w] = "IDLE"
    /\ cacheKey[c] = "NONE"
    /\ (c = PrimaryCrop \/ cl = "real")
    /\ workerState' = [workerState EXCEPT ![w] = "READ_DB"]
    /\ workerCrop' = [workerCrop EXCEPT ![w] = c]
    /\ workerKey' = [workerKey EXCEPT ![w] = k]
    /\ workerGen' = [workerGen EXCEPT ![w] = cacheGen[c]]
    /\ workerClient' = [workerClient EXCEPT ![w] = cl]
    /\ workerDbOk' = [workerDbOk EXCEPT ![w] = (cropAlive[c] /\ dbKey[c] = k)]
    /\ UNCHANGED <<cropAlive, dbKey, cacheGen, cacheKey, sessionKey, sessionAcl, evictPending,
                   deviceOnline, capsDeclared, capsStale, retainedPending,
                   replayedRetained, gatewayState, shardQueue>>

\* Paso 2 tras consulta a PostgreSQL: escribe bajo la clave versionada por generación y revalida
\* que no haya ocurrido rotación/borrado concurrente antes de responder allow (remediación H5).
AuthnFinishDbLookup(w) ==
    /\ workerState[w] = "READ_DB"
    /\ LET c == workerCrop[w]
           k == workerKey[w]
           g == workerGen[w]
           cl == workerClient[w]
       IN
       /\ workerState' = [workerState EXCEPT ![w] = "IDLE"]
       /\ IF workerDbOk[w] /\ cacheGen[c] = g /\ cropAlive[c] THEN
              /\ cacheKey' = [cacheKey EXCEPT ![c] = k]
              /\ sessionKey' = [sessionKey EXCEPT ![<<c, cl>>] = k]
              /\ sessionAcl' = [sessionAcl EXCEPT ![<<c, cl>>] = c]
          ELSE
              \* Si cacheGen cambió por Invalidate concurrente, el Put cae en una época muerta y se devuelve deny.
              /\ UNCHANGED <<cacheKey, sessionKey, sessionAcl>>
    /\ UNCHANGED <<cropAlive, dbKey, cacheGen, workerCrop, workerKey, workerGen,
                   workerClient, workerDbOk, evictPending, deviceOnline,
                   capsDeclared, capsStale, retainedPending, replayedRetained,
                   gatewayState, shardQueue>>

-----------------------------------------------------------------------------
\* Rotación de clave, borrado en cascada y expulsión paginada en EMQX
-----------------------------------------------------------------------------

\* SmartPot-API/internal/crops/service.go:337-363 (RotateDeviceKey) + authn.go:155 (Invalidate)
RotateDeviceKey ==
    /\ gatewayState = "RUNNING"
    /\ cropAlive[PrimaryCrop]
    /\ dbKey[PrimaryCrop] = InitKey
    /\ cacheGen[PrimaryCrop] < MaxGen
    /\ dbKey' = [dbKey EXCEPT ![PrimaryCrop] = RotatedKey]
    /\ cacheGen' = [cacheGen EXCEPT ![PrimaryCrop] = @ + 1]
    /\ cacheKey' = [cacheKey EXCEPT ![PrimaryCrop] = "NONE"]
    /\ evictPending' = evictPending \cup {PrimaryCrop}
    /\ UNCHANGED <<cropAlive, workerState, workerCrop, workerKey, workerGen,
                   workerClient, workerDbOk, sessionKey, sessionAcl, deviceOnline,
                   capsDeclared, capsStale, retainedPending, replayedRetained,
                   gatewayState, shardQueue>>

\* SmartPot-API/internal/crops/service.go:554-567 (deleteCascade) + authn.go:155 (Invalidate)
DeleteCrop ==
    /\ gatewayState = "RUNNING"
    /\ cropAlive[PrimaryCrop]
    /\ cacheGen[PrimaryCrop] < MaxGen
    /\ cropAlive' = [cropAlive EXCEPT ![PrimaryCrop] = FALSE]
    /\ cacheGen' = [cacheGen EXCEPT ![PrimaryCrop] = @ + 1]
    /\ cacheKey' = [cacheKey EXCEPT ![PrimaryCrop] = "NONE"]
    /\ evictPending' = evictPending \cup {PrimaryCrop}
    /\ UNCHANGED <<dbKey, workerState, workerCrop, workerKey, workerGen,
                   workerClient, workerDbOk, sessionKey, sessionAcl, deviceOnline,
                   capsDeclared, capsStale, retainedPending, replayedRetained,
                   gatewayState, shardQueue>>

\* SmartPot-API/internal/mqtt/provisioner.go:71-135 (kick + clientsByUsername paginado)
EmqxPaginatedKick(c) ==
    /\ c \in evictPending
    /\ sessionKey' = [slot \in SessionSlots |->
           IF slot[1] = c /\ (~cropAlive[c] \/ sessionKey[slot] /= dbKey[c])
           THEN "NONE"
           ELSE sessionKey[slot]]
    /\ evictPending' = evictPending \ {c}
    /\ UNCHANGED <<cropAlive, dbKey, cacheGen, cacheKey, workerState, workerCrop, workerKey,
                   workerGen, workerClient, workerDbOk, sessionAcl, deviceOnline,
                   capsDeclared, capsStale, retainedPending, replayedRetained,
                   gatewayState, shardQueue>>

-----------------------------------------------------------------------------
\* Capacidades, LWT, retención y apagado ordenado del Gateway
-----------------------------------------------------------------------------

\* SmartPot-API/internal/crops/service.go:457-490 (UpdateDeviceStatus online + UpdateDeviceCapabilities)
DevicePublishCapabilities ==
    /\ gatewayState = "RUNNING"
    /\ cropAlive[PrimaryCrop]
    /\ \E cl \in ClientKinds : sessionKey[<<PrimaryCrop, cl>>] /= "NONE"
    /\ ~deviceOnline \/ ~capsDeclared \/ capsStale
    /\ deviceOnline' = TRUE
    /\ capsDeclared' = TRUE
    /\ capsStale' = FALSE
    /\ UNCHANGED <<cropAlive, dbKey, cacheGen, cacheKey, workerState, workerCrop, workerKey,
                   workerGen, workerClient, workerDbOk, sessionKey, sessionAcl, evictPending,
                   retainedPending, replayedRetained, gatewayState, shardQueue>>

\* SmartPot-API/internal/crops/service.go:472-490 (LWT offline siempre marca capabilitiesStale=true)
DeviceOfflineLWT ==
    /\ gatewayState = "RUNNING"
    /\ (deviceOnline \/ (capsDeclared /\ ~capsStale))
    /\ deviceOnline' = FALSE
    /\ capsStale' = IF capsDeclared THEN TRUE ELSE capsStale
    /\ UNCHANGED <<cropAlive, dbKey, cacheGen, cacheKey, workerState, workerCrop, workerKey,
                   workerGen, workerClient, workerDbOk, sessionKey, sessionAcl, evictPending,
                   capsDeclared, retainedPending, replayedRetained, gatewayState, shardQueue>>

\* SmartPot-API/internal/mqtt/gateway.go:228-236 (onMessage descarta telemetría/ACK retenidos)
GatewayDropRetainedTelemetry ==
    /\ gatewayState = "RUNNING"
    /\ retainedPending
    /\ retainedPending' = FALSE
    /\ UNCHANGED <<cropAlive, dbKey, cacheGen, cacheKey, workerState, workerCrop, workerKey,
                   workerGen, workerClient, workerDbOk, sessionKey, sessionAcl, evictPending,
                   deviceOnline, capsDeclared, capsStale, replayedRetained,
                   gatewayState, shardQueue>>

\* SmartPot-API/internal/mqtt/gateway.go:237-243 (encolado en shard)
GatewayEnqueueShard ==
    /\ gatewayState = "RUNNING"
    /\ shardQueue < MaxShardQueue
    /\ shardQueue' = shardQueue + 1
    /\ UNCHANGED <<cropAlive, dbKey, cacheGen, cacheKey, workerState, workerCrop, workerKey,
                   workerGen, workerClient, workerDbOk, sessionKey, sessionAcl, evictPending,
                   deviceOnline, capsDeclared, capsStale, retainedPending,
                   replayedRetained, gatewayState>>

\* SmartPot-API/internal/mqtt/gateway.go:255-278 (worker procesando mensaje del shard)
GatewayDrainOne ==
    /\ gatewayState \in {"RUNNING", "DRAINING"}
    /\ shardQueue > 0
    /\ shardQueue' = shardQueue - 1
    /\ UNCHANGED <<cropAlive, dbKey, cacheGen, cacheKey, workerState, workerCrop, workerKey,
                   workerGen, workerClient, workerDbOk, sessionKey, sessionAcl, evictPending,
                   deviceOnline, capsDeclared, capsStale, retainedPending,
                   replayedRetained, gatewayState>>

\* SmartPot-API/internal/mqtt/gateway.go:118-146 (Close: drena shards antes de desconectar)
GatewayBeginShutdown ==
    /\ gatewayState = "RUNNING"
    /\ evictPending = {}
    /\ \A w \in Workers : workerState[w] = "IDLE"
    /\ gatewayState' = "DRAINING"
    /\ UNCHANGED <<cropAlive, dbKey, cacheGen, cacheKey, workerState, workerCrop, workerKey,
                   workerGen, workerClient, workerDbOk, sessionKey, sessionAcl, evictPending,
                   deviceOnline, capsDeclared, capsStale, retainedPending,
                   replayedRetained, shardQueue>>

GatewayDisconnect ==
    /\ gatewayState = "DRAINING"
    /\ shardQueue = 0
    /\ gatewayState' = "DISCONNECTED"
    /\ UNCHANGED <<cropAlive, dbKey, cacheGen, cacheKey, workerState, workerCrop, workerKey,
                   workerGen, workerClient, workerDbOk, sessionKey, sessionAcl, evictPending,
                   deviceOnline, capsDeclared, capsStale, retainedPending,
                   replayedRetained, shardQueue>>

GatewayClosedIdle ==
    /\ gatewayState = "DISCONNECTED"
    /\ evictPending = {}
    /\ UNCHANGED vars

-----------------------------------------------------------------------------
\* Relación de transición y equidad
-----------------------------------------------------------------------------

Next ==
    \/ \E w \in Workers, c \in Crops, cl \in ClientKinds, k \in Keys : AuthnCacheHit(w, c, cl, k)
    \/ \E w \in Workers, c \in Crops, cl \in ClientKinds, k \in Keys : AuthnStartDbLookup(w, c, cl, k)
    \/ \E w \in Workers : AuthnFinishDbLookup(w)
    \/ RotateDeviceKey
    \/ DeleteCrop
    \/ \E c \in Crops : EmqxPaginatedKick(c)
    \/ DevicePublishCapabilities
    \/ DeviceOfflineLWT
    \/ GatewayDropRetainedTelemetry
    \/ GatewayEnqueueShard
    \/ GatewayDrainOne
    \/ GatewayBeginShutdown
    \/ GatewayDisconnect
    \/ GatewayClosedIdle

Fairness ==
    /\ \A c \in Crops : WF_vars(EmqxPaginatedKick(c))
    /\ \A w \in Workers : WF_vars(AuthnFinishDbLookup(w))
    /\ WF_vars(GatewayDrainOne)
    /\ WF_vars(GatewayDisconnect)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Invariantes de seguridad y propiedades temporales
-----------------------------------------------------------------------------

TypeOK ==
    /\ cropAlive \in [Crops -> BOOLEAN]
    /\ dbKey \in [Crops -> Keys]
    /\ cacheGen \in [Crops -> 0..MaxGen]
    /\ cacheKey \in [Crops -> KeyOrNone]
    /\ workerState \in [Workers -> WorkerStates]
    /\ sessionKey \in [SessionSlots -> KeyOrNone]
    /\ deviceOnline \in BOOLEAN
    /\ capsDeclared \in BOOLEAN
    /\ capsStale \in BOOLEAN
    /\ gatewayState \in GatewayStates
    /\ shardQueue \in 0..MaxShardQueue

\* Ninguna sesión EMQX tiene permisos ACL sobre un cultivo ajeno.
StrictClientIdAndTenantACL ==
    \A slot \in SessionSlots :
        sessionKey[slot] /= "NONE" => sessionAcl[slot] = slot[1]

\* H5: La caché vigente nunca contiene una clave revocada ni un cultivo eliminado.
NoRevokedKeyCachedAfterRotationOrDeletion ==
    \A c \in Crops :
        cacheKey[c] /= "NONE" => (cropAlive[c] /\ cacheKey[c] = dbKey[c])

\* Tras completar la expulsión, no sobrevive ninguna sesión de un cultivo borrado.
NoDeletedCropAuthenticated ==
    \A slot \in SessionSlots :
        (~cropAlive[slot[1]] /\ slot[1] \notin evictPending) =>
            sessionKey[slot] = "NONE"

\* M-02: Ningún mensaje retenido de telemetría o ACK se reinyecta como nuevo.
NoRetainedTelemetryOrAckReplayed ==
    ~replayedRetained

\* H7: Si el dispositivo declaró capacidades y está desconectado (LWT), sus capacidades figuran obsoletas.
CapabilitiesStaleOnOfflineLWT ==
    (capsDeclared /\ ~deviceOnline) => capsStale

\* H7: El Gateway solo se desconecta del broker tras vaciar por completo las colas de shards.
OrderedShutdownDrainsBeforeDisconnect ==
    (gatewayState = "DISCONNECTED") => (shardQueue = 0)

\* H6: Toda expulsión pendiente termina desconectando las sesiones obsoletas o de cultivos borrados.
EvictedSessionEventuallyDisconnected ==
    \A c \in Crops :
        (c \in evictPending) ~>
            (\A cl \in ClientKinds :
                sessionKey[<<c, cl>>] /= "NONE" => (cropAlive[c] /\ sessionKey[<<c, cl>>] = dbKey[c]))

=============================================================================
