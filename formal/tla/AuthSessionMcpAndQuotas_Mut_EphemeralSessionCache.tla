------------ MODULE AuthSessionMcpAndQuotas_Mut_EphemeralSessionCache ------------
\* Mutación negativa (reproduce el bug H8 real en SmartPot-API/internal/security/jwt.go:142-227):
\* userVersion y jwt:revoked:* viven solo en Valkey efímero (sin persistencia); tras un reinicio
\* o desalojo volatile-lru, Valkey devuelve miss -> userVersion = 0, resucitando JWT revocados/borrados
\* (H8-A) y expulsando sesiones vigentes con ver = 1 (H8-B).

EXTENDS AuthSessionMcpAndQuotas

\* Emula jwt.go:220-235 exactamente: miss en Valkey devuelve 0 (sin consultar PostgreSQL).
CacheOnlyUserVer(u) ==
    IF cacheUserVer[u] = -2 THEN 0 ELSE cacheUserVer[u]

ValidateJwtCacheOnly(tok) ==
    /\ mode = "SESSION_RESET"
    /\ tok \in issuedJwts
    /\ LET accepted == (tok.jti \notin cacheRevokedJti) /\ (tok.ver = CacheOnlyUserVer(tok.user))
           expected == JwtShouldBeValid(tok)
       IN
       /\ badJwtAccepted' = (badJwtAccepted \/ (accepted /\ ~expected))
       /\ validJwtRejected' = (validJwtRejected \/ (~accepted /\ expected))
    /\ UNCHANGED <<mode, clock, userAlive, dbAvailable, dbUserVer, dbRevokedJti, cacheUserVer, cacheRevokedJti,
                   issuedJwts, totalCrops, virtualCrops, cropLockHolder,
                   workerCropStep, workerCropUser, activeConns, connLockHolder,
                   workerConnStep, workerConnUser, resetPresent, resetConsumedCount,
                   mcpTokenOwner, mcpTokenScope, mcpTokenActive, mcpCacheValid,
                   mcpCacheAt, readScopeMutated, deviceKeyLeaked, revokedMcpAccepted>>

NextMut ==
    \/ \E u \in Users, jti \in JtiSet : IssueJwt(u, jti)
    \/ \E tok \in issuedJwts : ValidateJwtCacheOnly(tok)
    \/ \E tok \in issuedJwts : LogoutRevokeJwt(tok)
    \/ \E u \in Users : ChangePasswordBump(u)
    \/ \E u \in Users : DeleteAccount(u)
    \/ ValkeyRestartOrEvict
    \/ TerminalIdle

SpecMut == Init /\ [][NextMut]_vars

=============================================================================
