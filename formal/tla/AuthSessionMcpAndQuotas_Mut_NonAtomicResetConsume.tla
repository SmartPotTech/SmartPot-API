------------ MODULE AuthSessionMcpAndQuotas_Mut_NonAtomicResetConsume ------------
\* Mutación negativa (H9): reemplaza DELETE ... RETURNING atómico por Find + Delete no atómico,
\* permitiendo que dos peticiones concurrentes reutilicen el mismo token de recuperación.

EXTENDS AuthSessionMcpAndQuotas

VARIABLES resetReadBy

varsMut == <<vars, resetReadBy>>

InitMut ==
    /\ Init
    /\ resetReadBy = [w \in Workers |-> FALSE]

ResetFind(w, r) ==
    /\ ~resetReadBy[w]
    /\ resetPresent[r]
    /\ resetReadBy' = [resetReadBy EXCEPT ![w] = TRUE]
    /\ UNCHANGED vars

ResetApplyAndDelete(w, r) ==
    /\ resetReadBy[w]
    /\ resetReadBy' = [resetReadBy EXCEPT ![w] = FALSE]
    /\ resetPresent' = [resetPresent EXCEPT ![r] = FALSE]
    /\ resetConsumedCount' = [resetConsumedCount EXCEPT ![r] = @ + 1]
    /\ UNCHANGED <<mode, clock, userAlive, dbAvailable, dbUserVer, dbRevokedJti, cacheUserVer, cacheRevokedJti,
                   issuedJwts, badJwtAccepted, validJwtRejected, totalCrops, virtualCrops,
                   cropLockHolder, workerCropStep, workerCropUser, activeConns, connLockHolder,
                   workerConnStep, workerConnUser, mcpTokenOwner, mcpTokenScope, mcpTokenActive,
                   mcpCacheValid, mcpCacheAt, readScopeMutated, deviceKeyLeaked, revokedMcpAccepted>>

NextMut ==
    \/ \E w \in Workers, r \in ResetTokens : ResetFind(w, r)
    \/ \E w \in Workers, r \in ResetTokens : ResetApplyAndDelete(w, r)
    \/ (UNCHANGED varsMut)

SpecMut == InitMut /\ [][NextMut]_varsMut

=============================================================================
