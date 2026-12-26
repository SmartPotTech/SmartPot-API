------------- MODULE AuthSessionMcpAndQuotas_Mut_FailOpenOnDbError -------------
\* Mutación negativa (H8 fail-closed): si PostgreSQL falla durante un cache miss de Valkey,
\* degradar a versión 0 en lugar de fallar cerrado permite aceptar JWT revocados o borrados.

EXTENDS AuthSessionMcpAndQuotas

ValidateJwtFailOpen(tok) ==
    /\ mode = "SESSION_RESET"
    /\ tok \in issuedJwts
    /\ LET cacheVer == IF cacheUserVer[tok.user] = -2 THEN 0 ELSE cacheUserVer[tok.user]
           accepted ==
               IF dbAvailable THEN (~EffectiveRevoked(tok.jti)) /\ (tok.ver = dbUserVer[tok.user])
               ELSE (tok.jti \notin cacheRevokedJti) /\ (tok.ver = cacheVer)
           expected == JwtShouldBeValid(tok)
       IN
       /\ badJwtAccepted' = (badJwtAccepted \/ (accepted /\ ~expected))
       /\ validJwtRejected' = (validJwtRejected \/ (dbAvailable /\ ~accepted /\ expected))
    /\ UNCHANGED <<mode, clock, userAlive, dbAvailable, dbUserVer, dbRevokedJti, cacheUserVer,
                   cacheRevokedJti, issuedJwts, totalCrops, virtualCrops, cropLockHolder,
                   workerCropStep, workerCropUser, activeConns, connLockHolder,
                   workerConnStep, workerConnUser, resetPresent, resetConsumedCount,
                   mcpTokenOwner, mcpTokenScope, mcpTokenActive, mcpCacheValid,
                   mcpCacheAt, readScopeMutated, deviceKeyLeaked, revokedMcpAccepted>>

NextMut ==
    \/ \E u \in Users, jti \in JtiSet : IssueJwt(u, jti)
    \/ \E tok \in issuedJwts : ValidateJwtFailOpen(tok)
    \/ \E tok \in issuedJwts : LogoutRevokeJwt(tok)
    \/ \E u \in Users : ChangePasswordBump(u)
    \/ \E u \in Users : DeleteAccount(u)
    \/ ValkeyRestartOrEvict
    \/ ToggleDbOutage
    \/ TerminalIdle

SpecMut == Init /\ [][NextMut]_vars

=============================================================================
