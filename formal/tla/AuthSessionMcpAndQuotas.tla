----------------------- MODULE AuthSessionMcpAndQuotas -----------------------
\* Especificación formal de sesiones JWT, cuotas transaccionales, tokens de recuperación y MCP.
\* Modela:
\*   - SmartPot-API/internal/security/jwt.go (IssueContext, ParseContext, RevokeContext, BumpUserVersionContext, ForgetUser)
\*   - SmartPot-API/internal/storage/postgres/session.go (CheckSession, SessionVersion, BumpSessionVersion, RevokeJTI)
\*   - SmartPot-API/internal/security/guard.go (Guard, connectionAllowed, bloqueos de alcance y /device)
\*   - SmartPot-API/internal/auth/service.go y storage/postgres/authtokens.go (ConsumeByTokenHash atómico)
\*   - SmartPot-API/internal/storage/postgres/crops.go (InsertWithQuota + pg_advisory_xact_lock)
\*   - SmartPot-API/internal/storage/postgres/connections.go (InsertWithQuota + pg_advisory_xact_lock)
\*   - SmartPot-MCP/app/core/security.py (TokenValidator 30 s TTL, on_unauthorized) y tools.py (redacción)

EXTENDS Integers, FiniteSets, TLC

CONSTANTS
    Users,          \* Cuentas de usuario (p. ej. {"u1", "u2"})
    Workers,        \* Peticiones concurrentes de creación/reset ({"w1", "w2"})
    MaxCrops,       \* Cupo total de cultivos por cuenta (acotado a 2; 20 en producción)
    MaxVirtual,     \* Cupo de cultivos virtuales por cuenta (acotado a 1; 5 en producción)
    MaxConnections, \* Cupo de conexiones spt_ por cuenta (acotado a 2; 10 en producción)
    MaxVer,         \* Máxima versión de sesión modelada
    MaxTime,        \* Horizonte de reloj lógico
    McpCacheTTL     \* Ventana de caché de validación en SmartPot-MCP (30 s en producción)

ASSUME Cardinality(Users) >= 2 /\ Cardinality(Workers) >= 2
ASSUME MaxCrops >= 2 /\ MaxVirtual >= 1 /\ MaxConnections >= 1 /\ MaxVer >= 1 /\ McpCacheTTL >= 1

Modes == {"SESSION_RESET", "QUOTAS", "MCP"}
CropKinds == {"REAL", "VIRTUAL"}
JtiSet == {1, 2}
ResetTokens == {"r1"}
McpTokens == {"t1", "t2"}

VARIABLES
    mode,               \* Dominio ortogonal elegido en Init (evita producto cartesiano artificial)
    clock,              \* Reloj lógico discreto (0..MaxTime)
    userAlive,          \* Existencia de la cuenta en PostgreSQL (tabla users)
    \* Estado durable de sesiones (H8: PostgreSQL users.session_version + revoked_jwt_tokens)
    dbAvailable,        \* Disponibilidad transitoria de PostgreSQL (FALSE fuerza rechazo fail-closed)
    dbUserVer,          \* Versión de sesión durable por usuario (-1 = cuenta borrada)
    dbRevokedJti,       \* Conjunto durable de JTI revocados en logout
    \* Caché efímera Valkey (puede reiniciarse o desalojar entradas en cualquier instante)
    cacheUserVer,       \* Versión cacheada en Valkey (-2 = miss)
    cacheRevokedJti,    \* JTI revocados presentes en Valkey
    issuedJwts,         \* JWT emitidos: {[jti, user, ver]}
    badJwtAccepted,     \* Bandera de seguridad H8-A: debe ser siempre FALSE
    validJwtRejected,   \* Bandera de disponibilidad H8-B (con DB operativa): debe ser siempre FALSE
    \* Cuotas transaccionales (H10) con bloqueo asesor por dueño
    totalCrops,         \* Cultivos totales persistidos por cuenta
    virtualCrops,       \* Cultivos virtuales persistidos por cuenta
    cropLockHolder,     \* Dueño del pg_advisory_xact_lock de crops por usuario ("NONE" o worker)
    workerCropStep,     \* Fase del worker ("IDLE", "CHECKED_REAL", "CHECKED_VIRTUAL")
    workerCropUser,     \* Usuario objetivo del worker de creación de cultivo
    activeConns,        \* Conexiones activas por cuenta
    connLockHolder,     \* Dueño del pg_advisory_xact_lock de access_tokens por usuario
    workerConnStep,     \* Fase del worker de conexiones ("IDLE", "CHECKED")
    workerConnUser,     \* Usuario objetivo del worker de creación de conexión
    \* Tokens de recuperación de contraseña (H9)
    resetPresent,       \* Token presente en password_reset_tokens
    resetConsumedCount, \* Veces que el token logró cambiar contraseña (debe ser <= 1)
    \* Tokens de conexión MCP spt_ y caché de 30 s (H11)
    mcpTokenOwner,      \* Dueño de cada token spt_
    mcpTokenScope,      \* Alcance READ / CONTROL
    mcpTokenActive,     \* Existencia de la fila en access_tokens (FALSE = revocado)
    mcpCacheValid,      \* Caché local de TokenValidator ("NONE", "ALLOW", "DENY")
    mcpCacheAt,         \* Instante de cacheo en TokenValidator
    readScopeMutated,   \* Bandera H11: una conexión READ mutó estado (debe ser FALSE)
    deviceKeyLeaked,    \* Bandera H11: una llamada MCP obtuvo credenciales de dispositivo (debe ser FALSE)
    revokedMcpAccepted  \* Bandera H11: un token revocado pasó API o caché MCP vencida (debe ser FALSE)

vars == <<
    mode, clock, userAlive, dbAvailable, dbUserVer, dbRevokedJti, cacheUserVer, cacheRevokedJti,
    issuedJwts, badJwtAccepted, validJwtRejected, totalCrops, virtualCrops,
    cropLockHolder, workerCropStep, workerCropUser, activeConns, connLockHolder,
    workerConnStep, workerConnUser, resetPresent, resetConsumedCount,
    mcpTokenOwner, mcpTokenScope, mcpTokenActive, mcpCacheValid, mcpCacheAt,
    readScopeMutated, deviceKeyLeaked, revokedMcpAccepted
>>

-----------------------------------------------------------------------------
\* Funciones auxiliares
-----------------------------------------------------------------------------

AnyUser == CHOOSE u \in Users : TRUE
SecondUser == CHOOSE u \in Users : u /= AnyUser

EffectiveUserVer(u) ==
    IF cacheUserVer[u] /= -2 THEN cacheUserVer[u] ELSE dbUserVer[u]

EffectiveRevoked(jti) ==
    (jti \in cacheRevokedJti) \/ (jti \in dbRevokedJti)

JwtShouldBeValid(tok) ==
    /\ userAlive[tok.user]
    /\ tok.jti \notin dbRevokedJti
    /\ tok.ver = dbUserVer[tok.user]

-----------------------------------------------------------------------------
\* Estado inicial
-----------------------------------------------------------------------------

Init ==
    /\ mode \in Modes
    /\ clock = 0
    /\ userAlive = [u \in Users |-> TRUE]
    /\ dbAvailable = TRUE
    /\ dbUserVer = [u \in Users |-> 0]
    /\ dbRevokedJti = {}
    /\ cacheUserVer = [u \in Users |-> -2]
    /\ cacheRevokedJti = {}
    /\ issuedJwts = {}
    /\ badJwtAccepted = FALSE
    /\ validJwtRejected = FALSE
    /\ totalCrops = [u \in Users |-> 0]
    /\ virtualCrops = [u \in Users |-> 0]
    /\ cropLockHolder = [u \in Users |-> "NONE"]
    /\ workerCropStep = [w \in Workers |-> "IDLE"]
    /\ workerCropUser = [w \in Workers |-> AnyUser]
    /\ activeConns = [u \in Users |-> 0]
    /\ connLockHolder = [u \in Users |-> "NONE"]
    /\ workerConnStep = [w \in Workers |-> "IDLE"]
    /\ workerConnUser = [w \in Workers |-> AnyUser]
    /\ resetPresent = [r \in ResetTokens |-> TRUE]
    /\ resetConsumedCount = [r \in ResetTokens |-> 0]
    /\ mcpTokenOwner = [t \in McpTokens |-> IF t = "t1" THEN AnyUser ELSE SecondUser]
    /\ mcpTokenScope = [t \in McpTokens |-> IF t = "t1" THEN "READ" ELSE "CONTROL"]
    /\ mcpTokenActive = [t \in McpTokens |-> TRUE]
    /\ mcpCacheValid = [t \in McpTokens |-> "NONE"]
    /\ mcpCacheAt = [t \in McpTokens |-> 0]
    /\ readScopeMutated = FALSE
    /\ deviceKeyLeaked = FALSE
    /\ revokedMcpAccepted = FALSE

-----------------------------------------------------------------------------
\* Acciones de sesión JWT, recuperación de contraseña y fallos de caché/DB (H8, H9)
-----------------------------------------------------------------------------

\* SmartPot-API/internal/security/jwt.go:97-122 (IssueContext lee versión durable de PostgreSQL)
IssueJwt(u, jti) ==
    /\ mode = "SESSION_RESET"
    /\ u = AnyUser
    /\ dbAvailable
    /\ userAlive[u]
    /\ ~\E tok \in issuedJwts : tok.jti = jti
    /\ LET v == dbUserVer[u] IN
       /\ issuedJwts' = issuedJwts \cup {[jti |-> jti, user |-> u, ver |-> v]}
       /\ cacheUserVer' = [cacheUserVer EXCEPT ![u] = v]
    /\ UNCHANGED <<mode, clock, userAlive, dbAvailable, dbUserVer, dbRevokedJti, cacheRevokedJti,
                   badJwtAccepted, validJwtRejected, totalCrops, virtualCrops,
                   cropLockHolder, workerCropStep, workerCropUser, activeConns,
                   connLockHolder, workerConnStep, workerConnUser, resetPresent,
                   resetConsumedCount, mcpTokenOwner, mcpTokenScope, mcpTokenActive,
                   mcpCacheValid, mcpCacheAt, readScopeMutated, deviceKeyLeaked,
                   revokedMcpAccepted>>

\* SmartPot-API/internal/security/jwt.go:151-214 (ParseContext con respaldo durable fail-closed)
ValidateJwt(tok) ==
    /\ mode = "SESSION_RESET"
    /\ tok \in issuedJwts
    /\ LET accepted ==
               IF ~dbAvailable THEN FALSE
               ELSE (~EffectiveRevoked(tok.jti)) /\ (tok.ver = dbUserVer[tok.user])
           expected == JwtShouldBeValid(tok)
       IN
       /\ badJwtAccepted' = (badJwtAccepted \/ (accepted /\ ~expected))
       /\ validJwtRejected' = (validJwtRejected \/ (dbAvailable /\ ~accepted /\ expected))
       /\ IF dbAvailable THEN
              /\ cacheUserVer' = [cacheUserVer EXCEPT ![tok.user] = dbUserVer[tok.user]]
              /\ cacheRevokedJti' = IF tok.jti \in dbRevokedJti THEN cacheRevokedJti \cup {tok.jti} ELSE cacheRevokedJti
          ELSE
              /\ UNCHANGED <<cacheUserVer, cacheRevokedJti>>
    /\ UNCHANGED <<mode, clock, userAlive, dbAvailable, dbUserVer, dbRevokedJti,
                   issuedJwts, totalCrops, virtualCrops, cropLockHolder,
                   workerCropStep, workerCropUser, activeConns, connLockHolder,
                   workerConnStep, workerConnUser, resetPresent, resetConsumedCount,
                   mcpTokenOwner, mcpTokenScope, mcpTokenActive, mcpCacheValid,
                   mcpCacheAt, readScopeMutated, deviceKeyLeaked, revokedMcpAccepted>>

\* SmartPot-API/internal/security/jwt.go:223-244 (RevokeContext persiste en revoked_jwt_tokens + Valkey)
LogoutRevokeJwt(tok) ==
    /\ mode = "SESSION_RESET"
    /\ dbAvailable
    /\ tok \in issuedJwts
    /\ tok.jti \notin dbRevokedJti
    /\ dbRevokedJti' = dbRevokedJti \cup {tok.jti}
    /\ cacheRevokedJti' = cacheRevokedJti \cup {tok.jti}
    /\ UNCHANGED <<mode, clock, userAlive, dbAvailable, dbUserVer, cacheUserVer, issuedJwts,
                   badJwtAccepted, validJwtRejected, totalCrops, virtualCrops,
                   cropLockHolder, workerCropStep, workerCropUser, activeConns,
                   connLockHolder, workerConnStep, workerConnUser, resetPresent,
                   resetConsumedCount, mcpTokenOwner, mcpTokenScope, mcpTokenActive,
                   mcpCacheValid, mcpCacheAt, readScopeMutated, deviceKeyLeaked,
                   revokedMcpAccepted>>

\* SmartPot-API/internal/users/service.go:84-112 y jwt.go:254-273 (BumpUserVersionContext atómico en PostgreSQL)
ChangePasswordBump(u) ==
    /\ mode = "SESSION_RESET"
    /\ u = AnyUser
    /\ dbAvailable
    /\ userAlive[u]
    /\ dbUserVer[u] < MaxVer
    /\ dbUserVer' = [dbUserVer EXCEPT ![u] = @ + 1]
    /\ cacheUserVer' = [cacheUserVer EXCEPT ![u] = dbUserVer[u] + 1]
    /\ UNCHANGED <<mode, clock, userAlive, dbAvailable, dbRevokedJti, cacheRevokedJti, issuedJwts,
                   badJwtAccepted, validJwtRejected, totalCrops, virtualCrops,
                   cropLockHolder, workerCropStep, workerCropUser, activeConns,
                   connLockHolder, workerConnStep, workerConnUser, resetPresent,
                   resetConsumedCount, mcpTokenOwner, mcpTokenScope, mcpTokenActive,
                   mcpCacheValid, mcpCacheAt, readScopeMutated, deviceKeyLeaked,
                   revokedMcpAccepted>>

\* SmartPot-API/internal/users/service.go:116-138 y jwt.go:277-284 (DeleteAccount borra users + ForgetUser)
DeleteAccount(u) ==
    /\ mode \in {"SESSION_RESET", "MCP"}
    /\ u = AnyUser
    /\ dbAvailable
    /\ userAlive[u]
    /\ userAlive' = [userAlive EXCEPT ![u] = FALSE]
    /\ dbUserVer' = [dbUserVer EXCEPT ![u] = -1]
    /\ cacheUserVer' = [cacheUserVer EXCEPT ![u] = -1]
    \* Borrado en cascada de conexiones (SmartPot-API/cmd/api/main.go:164)
    /\ mcpTokenActive' = [t \in McpTokens |-> IF mcpTokenOwner[t] = u THEN FALSE ELSE mcpTokenActive[t]]
    /\ UNCHANGED <<mode, clock, dbAvailable, dbRevokedJti, cacheRevokedJti, issuedJwts,
                   badJwtAccepted, validJwtRejected, totalCrops, virtualCrops,
                   cropLockHolder, workerCropStep, workerCropUser, activeConns,
                   connLockHolder, workerConnStep, workerConnUser, resetPresent,
                   resetConsumedCount, mcpTokenOwner, mcpTokenScope, mcpCacheValid,
                   mcpCacheAt, readScopeMutated, deviceKeyLeaked, revokedMcpAccepted>>

\* Reinicio o desalojo volatile-lru de Valkey (SmartPot-Cache/tests/smoke.sh:57)
ValkeyRestartOrEvict ==
    /\ mode = "SESSION_RESET"
    /\ (cacheRevokedJti /= {} \/ \E u \in Users : cacheUserVer[u] /= -2)
    /\ cacheUserVer' = [u \in Users |-> -2]
    /\ cacheRevokedJti' = {}
    /\ UNCHANGED <<mode, clock, userAlive, dbAvailable, dbUserVer, dbRevokedJti, issuedJwts,
                   badJwtAccepted, validJwtRejected, totalCrops, virtualCrops,
                   cropLockHolder, workerCropStep, workerCropUser, activeConns,
                   connLockHolder, workerConnStep, workerConnUser, resetPresent,
                   resetConsumedCount, mcpTokenOwner, mcpTokenScope, mcpTokenActive,
                   mcpCacheValid, mcpCacheAt, readScopeMutated, deviceKeyLeaked,
                   revokedMcpAccepted>>

\* Caída o recuperación transitoria de PostgreSQL para verificar rechazo fail-closed (H8)
ToggleDbOutage ==
    /\ mode = "SESSION_RESET"
    /\ issuedJwts /= {}
    /\ dbAvailable' = ~dbAvailable
    /\ UNCHANGED <<mode, clock, userAlive, dbUserVer, dbRevokedJti, cacheUserVer,
                   cacheRevokedJti, issuedJwts, badJwtAccepted, validJwtRejected,
                   totalCrops, virtualCrops, cropLockHolder, workerCropStep,
                   workerCropUser, activeConns, connLockHolder, workerConnStep,
                   workerConnUser, resetPresent, resetConsumedCount, mcpTokenOwner,
                   mcpTokenScope, mcpTokenActive, mcpCacheValid, mcpCacheAt,
                   readScopeMutated, deviceKeyLeaked, revokedMcpAccepted>>

\* SmartPot-API/internal/storage/postgres/authtokens.go:30-35 (DELETE ... RETURNING atómico)
ConsumeResetTokenAtomic(r) ==
    /\ mode = "SESSION_RESET"
    /\ dbAvailable
    /\ resetPresent[r]
    /\ resetPresent' = [resetPresent EXCEPT ![r] = FALSE]
    /\ resetConsumedCount' = [resetConsumedCount EXCEPT ![r] = @ + 1]
    /\ UNCHANGED <<mode, clock, userAlive, dbAvailable, dbUserVer, dbRevokedJti, cacheUserVer,
                   cacheRevokedJti, issuedJwts, badJwtAccepted, validJwtRejected,
                   totalCrops, virtualCrops, cropLockHolder, workerCropStep,
                   workerCropUser, activeConns, connLockHolder, workerConnStep,
                   workerConnUser, mcpTokenOwner, mcpTokenScope, mcpTokenActive,
                   mcpCacheValid, mcpCacheAt, readScopeMutated, deviceKeyLeaked,
                   revokedMcpAccepted>>

-----------------------------------------------------------------------------
\* Cuotas transaccionales con pg_advisory_xact_lock (H10)
-----------------------------------------------------------------------------

\* SmartPot-API/internal/storage/postgres/crops.go:175-199 (Begin + advisory lock + count check)
CropQuotaAcquireAndCheck(w, u, kind) ==
    /\ mode = "QUOTAS"
    /\ u = AnyUser
    /\ userAlive[u]
    /\ workerCropStep[w] = "IDLE"
    /\ cropLockHolder[u] = "NONE"
    /\ totalCrops[u] < MaxCrops
    /\ (kind = "VIRTUAL" => virtualCrops[u] < MaxVirtual)
    /\ cropLockHolder' = [cropLockHolder EXCEPT ![u] = w]
    /\ workerCropStep' = [workerCropStep EXCEPT ![w] = IF kind = "VIRTUAL" THEN "CHECKED_VIRTUAL" ELSE "CHECKED_REAL"]
    /\ workerCropUser' = [workerCropUser EXCEPT ![w] = u]
    /\ UNCHANGED <<mode, clock, userAlive, dbAvailable, dbUserVer, dbRevokedJti, cacheUserVer,
                   cacheRevokedJti, issuedJwts, badJwtAccepted, validJwtRejected,
                   totalCrops, virtualCrops, activeConns, connLockHolder,
                   workerConnStep, workerConnUser, resetPresent, resetConsumedCount,
                   mcpTokenOwner, mcpTokenScope, mcpTokenActive, mcpCacheValid,
                   mcpCacheAt, readScopeMutated, deviceKeyLeaked, revokedMcpAccepted>>

\* SmartPot-API/internal/storage/postgres/crops.go:195-199 (Insert + Commit libera advisory lock)
CropQuotaCommit(w) ==
    /\ mode = "QUOTAS"
    /\ workerCropStep[w] \in {"CHECKED_REAL", "CHECKED_VIRTUAL"}
    /\ LET u == workerCropUser[w] IN
       /\ totalCrops' = [totalCrops EXCEPT ![u] = @ + 1]
       /\ virtualCrops' = [virtualCrops EXCEPT ![u] = IF workerCropStep[w] = "CHECKED_VIRTUAL" THEN @ + 1 ELSE @]
       /\ cropLockHolder' = [cropLockHolder EXCEPT ![u] = "NONE"]
       /\ workerCropStep' = [workerCropStep EXCEPT ![w] = "IDLE"]
    /\ UNCHANGED <<mode, clock, userAlive, dbAvailable, dbUserVer, dbRevokedJti, cacheUserVer,
                   cacheRevokedJti, issuedJwts, badJwtAccepted, validJwtRejected,
                   workerCropUser, activeConns, connLockHolder, workerConnStep,
                   workerConnUser, resetPresent, resetConsumedCount, mcpTokenOwner,
                   mcpTokenScope, mcpTokenActive, mcpCacheValid, mcpCacheAt,
                   readScopeMutated, deviceKeyLeaked, revokedMcpAccepted>>

\* SmartPot-API/internal/storage/postgres/connections.go:57-81 (InsertWithQuota)
ConnQuotaAcquireAndCheck(w, u) ==
    /\ mode = "QUOTAS"
    /\ u = SecondUser
    /\ userAlive[u]
    /\ workerConnStep[w] = "IDLE"
    /\ connLockHolder[u] = "NONE"
    /\ activeConns[u] < MaxConnections
    /\ connLockHolder' = [connLockHolder EXCEPT ![u] = w]
    /\ workerConnStep' = [workerConnStep EXCEPT ![w] = "CHECKED"]
    /\ workerConnUser' = [workerConnUser EXCEPT ![w] = u]
    /\ UNCHANGED <<mode, clock, userAlive, dbAvailable, dbUserVer, dbRevokedJti, cacheUserVer,
                   cacheRevokedJti, issuedJwts, badJwtAccepted, validJwtRejected,
                   totalCrops, virtualCrops, cropLockHolder, workerCropStep,
                   workerCropUser, activeConns, resetPresent, resetConsumedCount,
                   mcpTokenOwner, mcpTokenScope, mcpTokenActive, mcpCacheValid,
                   mcpCacheAt, readScopeMutated, deviceKeyLeaked, revokedMcpAccepted>>

ConnQuotaCommit(w) ==
    /\ mode = "QUOTAS"
    /\ workerConnStep[w] = "CHECKED"
    /\ LET u == workerConnUser[w] IN
       /\ activeConns' = [activeConns EXCEPT ![u] = @ + 1]
       /\ connLockHolder' = [connLockHolder EXCEPT ![u] = "NONE"]
       /\ workerConnStep' = [workerConnStep EXCEPT ![w] = "IDLE"]
    /\ UNCHANGED <<mode, clock, userAlive, dbAvailable, dbUserVer, dbRevokedJti, cacheUserVer,
                   cacheRevokedJti, issuedJwts, badJwtAccepted, validJwtRejected,
                   totalCrops, virtualCrops, cropLockHolder, workerCropStep,
                   workerCropUser, workerConnUser, resetPresent, resetConsumedCount,
                   mcpTokenOwner, mcpTokenScope, mcpTokenActive, mcpCacheValid,
                   mcpCacheAt, readScopeMutated, deviceKeyLeaked, revokedMcpAccepted>>

-----------------------------------------------------------------------------
\* SmartPot-MCP: alcance READ/CONTROL, redacción de claves y revocación acotada (H11)
-----------------------------------------------------------------------------

\* SmartPot-API/internal/connections/service.go:100-115 (Revoke borra la fila en access_tokens)
RevokeMcpToken(t) ==
    /\ mode = "MCP"
    /\ mcpTokenActive[t]
    /\ mcpTokenActive' = [mcpTokenActive EXCEPT ![t] = FALSE]
    /\ UNCHANGED <<mode, clock, userAlive, dbAvailable, dbUserVer, dbRevokedJti, cacheUserVer,
                   cacheRevokedJti, issuedJwts, badJwtAccepted, validJwtRejected,
                   totalCrops, virtualCrops, cropLockHolder, workerCropStep,
                   workerCropUser, activeConns, connLockHolder, workerConnStep,
                   workerConnUser, resetPresent, resetConsumedCount, mcpTokenOwner,
                   mcpTokenScope, mcpCacheValid, mcpCacheAt, readScopeMutated,
                   deviceKeyLeaked, revokedMcpAccepted>>

\* SmartPot-MCP/app/core/security.py:88-127 + api_client.py:77-79 + guard.go:228-246
McpRequest(t, kind) ==
    /\ mode = "MCP"
    /\ kind \in {"READ", "MUTATE", "DEVICE_KEY"}
    /\ LET cacheFresh == mcpCacheValid[t] /= "NONE" /\ (clock - mcpCacheAt[t]) <= McpCacheTTL
           middlewareAllows ==
               IF cacheFresh THEN mcpCacheValid[t] = "ALLOW"
               ELSE mcpTokenActive[t]
           apiAllowsAuth == mcpTokenActive[t]
           apiAllowsScope ==
               CASE kind = "READ" -> TRUE
                 [] kind = "MUTATE" -> (mcpTokenScope[t] = "CONTROL")
                 [] kind = "DEVICE_KEY" -> FALSE
       IN
       /\ IF ~cacheFresh THEN
              /\ mcpCacheValid' = [mcpCacheValid EXCEPT ![t] = IF apiAllowsAuth THEN "ALLOW" ELSE "DENY"]
              /\ mcpCacheAt' = [mcpCacheAt EXCEPT ![t] = clock]
          ELSE IF middlewareAllows /\ ~apiAllowsAuth THEN
              \* api_client.py:77-79: un 401 de la API invoca on_unauthorized e invalida la caché de inmediato.
              /\ mcpCacheValid' = [mcpCacheValid EXCEPT ![t] = "NONE"]
              /\ UNCHANGED mcpCacheAt
          ELSE
              /\ UNCHANGED <<mcpCacheValid, mcpCacheAt>>
       /\ readScopeMutated' = (readScopeMutated \/ (middlewareAllows /\ apiAllowsAuth /\ apiAllowsScope /\ kind = "MUTATE" /\ mcpTokenScope[t] = "READ"))
       /\ deviceKeyLeaked' = (deviceKeyLeaked \/ (middlewareAllows /\ apiAllowsAuth /\ apiAllowsScope /\ kind = "DEVICE_KEY"))
       /\ revokedMcpAccepted' = (revokedMcpAccepted \/ (~mcpTokenActive[t] /\ middlewareAllows /\ (apiAllowsAuth \/ ~cacheFresh)))
    /\ UNCHANGED <<mode, clock, userAlive, dbAvailable, dbUserVer, dbRevokedJti, cacheUserVer,
                   cacheRevokedJti, issuedJwts, badJwtAccepted, validJwtRejected,
                   totalCrops, virtualCrops, cropLockHolder, workerCropStep,
                   workerCropUser, activeConns, connLockHolder, workerConnStep,
                   workerConnUser, resetPresent, resetConsumedCount, mcpTokenOwner,
                   mcpTokenScope, mcpTokenActive>>

\* Avance de reloj para verificar caducidad del caché MCP de 30 s
AdvanceClock ==
    /\ mode = "MCP"
    /\ clock < MaxTime
    /\ clock' = clock + 1
    /\ UNCHANGED <<mode, userAlive, dbAvailable, dbUserVer, dbRevokedJti, cacheUserVer,
                   cacheRevokedJti, issuedJwts, badJwtAccepted, validJwtRejected,
                   totalCrops, virtualCrops, cropLockHolder, workerCropStep,
                   workerCropUser, activeConns, connLockHolder, workerConnStep,
                   workerConnUser, resetPresent, resetConsumedCount, mcpTokenOwner,
                   mcpTokenScope, mcpTokenActive, mcpCacheValid, mcpCacheAt,
                   readScopeMutated, deviceKeyLeaked, revokedMcpAccepted>>

TerminalIdle ==
    /\ \A w \in Workers : workerCropStep[w] = "IDLE" /\ workerConnStep[w] = "IDLE"
    /\ (mode = "MCP" => clock = MaxTime)
    /\ UNCHANGED vars

-----------------------------------------------------------------------------
\* Relación de transición
-----------------------------------------------------------------------------

Next ==
    \/ \E u \in Users, jti \in JtiSet : IssueJwt(u, jti)
    \/ \E tok \in issuedJwts : ValidateJwt(tok)
    \/ \E tok \in issuedJwts : LogoutRevokeJwt(tok)
    \/ \E u \in Users : ChangePasswordBump(u)
    \/ \E u \in Users : DeleteAccount(u)
    \/ ValkeyRestartOrEvict
    \/ ToggleDbOutage
    \/ \E r \in ResetTokens : ConsumeResetTokenAtomic(r)
    \/ \E w \in Workers, u \in Users, kind \in CropKinds : CropQuotaAcquireAndCheck(w, u, kind)
    \/ \E w \in Workers : CropQuotaCommit(w)
    \/ \E w \in Workers, u \in Users : ConnQuotaAcquireAndCheck(w, u)
    \/ \E w \in Workers : ConnQuotaCommit(w)
    \/ \E t \in McpTokens : RevokeMcpToken(t)
    \/ \E t \in McpTokens, kind \in {"READ", "MUTATE", "DEVICE_KEY"} : McpRequest(t, kind)
    \/ AdvanceClock
    \/ TerminalIdle

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* Invariantes de seguridad (H8, H9, H10, H11)
-----------------------------------------------------------------------------

TypeOK ==
    /\ mode \in Modes
    /\ clock \in 0..MaxTime
    /\ userAlive \in [Users -> BOOLEAN]
    /\ dbAvailable \in BOOLEAN
    /\ dbUserVer \in [Users -> -1..MaxVer]
    /\ totalCrops \in [Users -> 0..(MaxCrops + 2)]
    /\ virtualCrops \in [Users -> 0..(MaxVirtual + 2)]
    /\ activeConns \in [Users -> 0..(MaxConnections + 2)]
    /\ resetConsumedCount \in [ResetTokens -> 0..2]
    /\ badJwtAccepted \in BOOLEAN
    /\ validJwtRejected \in BOOLEAN
    /\ readScopeMutated \in BOOLEAN
    /\ deviceKeyLeaked \in BOOLEAN
    /\ revokedMcpAccepted \in BOOLEAN

\* H10: Ninguna carrera concurrente supera el cupo de cultivos totales ni virtuales.
CropQuotaNeverExceeded ==
    \A u \in Users : totalCrops[u] <= MaxCrops /\ virtualCrops[u] <= MaxVirtual

\* H10: Ninguna carrera concurrente supera el cupo de conexiones personales.
ConnectionQuotaNeverExceeded ==
    \A u \in Users : activeConns[u] <= MaxConnections

\* H9: Un token de recuperación de contraseña nunca se consume más de una vez.
PasswordResetTokenSingleUse ==
    \A r \in ResetTokens : resetConsumedCount[r] <= 1

\* H8-A: Ningún JWT revocado, de versión vieja o de cuenta borrada es aceptado (incluso tras reinicio de Valkey o caída de DB).
RevokedOrBumpedOrDeletedJwtRejected == ~badJwtAccepted

\* H8-B: Ningún JWT vigente y no revocado es rechazado por error tras reinicio o desalojo de Valkey cuando DB está operativa.
ValidCurrentJwtNotFalselyRejected == ~validJwtRejected

\* H11: Una conexión con alcance READ nunca muta estado.
McpReadScopeCannotMutate == ~readScopeMutated

\* H11: MCP nunca expone claves de dispositivo MQTT.
McpNeverExposesDeviceKeys == ~deviceKeyLeaked

\* H11: Un token MCP revocado nunca es aceptado por SmartPot-API ni por middleware fuera del TTL.
McpRevocationBoundedByCacheTTL == ~revokedMcpAccepted

=============================================================================
