-------------- MODULE AuthSessionMcpAndQuotas_Mut_NoAdvisoryLock --------------
\* Mutación negativa (H10): elimina pg_advisory_xact_lock en InsertWithQuota, permitiendo que dos
\* peticiones concurrentes pasen el conteo y superen MaxCrops / MaxVirtual (carrera TOCTOU).

EXTENDS AuthSessionMcpAndQuotas

CropQuotaNoLockCheck(w, u, kind) ==
    /\ mode = "QUOTAS"
    /\ u = AnyUser
    /\ userAlive[u]
    /\ workerCropStep[w] = "IDLE"
    /\ totalCrops[u] < MaxCrops
    /\ (kind = "VIRTUAL" => virtualCrops[u] < MaxVirtual)
    /\ workerCropStep' = [workerCropStep EXCEPT ![w] = IF kind = "VIRTUAL" THEN "CHECKED_VIRTUAL" ELSE "CHECKED_REAL"]
    /\ workerCropUser' = [workerCropUser EXCEPT ![w] = u]
    /\ UNCHANGED <<mode, clock, userAlive, dbAvailable, dbUserVer, dbRevokedJti, cacheUserVer, cacheRevokedJti,
                   issuedJwts, badJwtAccepted, validJwtRejected, totalCrops, virtualCrops,
                   cropLockHolder, activeConns, connLockHolder, workerConnStep, workerConnUser,
                   resetPresent, resetConsumedCount, mcpTokenOwner, mcpTokenScope,
                   mcpTokenActive, mcpCacheValid, mcpCacheAt, readScopeMutated, deviceKeyLeaked, revokedMcpAccepted>>

NextMut ==
    \/ \E w \in Workers, u \in Users, kind \in CropKinds : CropQuotaNoLockCheck(w, u, kind)
    \/ \E w \in Workers : CropQuotaCommit(w)
    \/ TerminalIdle

SpecMut == Init /\ [][NextMut]_vars

=============================================================================
