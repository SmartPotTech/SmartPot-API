-------------------- MODULE AuthSessionMcpAndQuotas_Trace --------------------
\* Validación de trazas reales (NDJSON) emitidas por SmartPot-API y SmartPot-MCP
\* contra la especificación AuthSessionMcpAndQuotas.

EXTENDS AuthSessionMcpAndQuotas, Sequences, Json, IOUtils

VARIABLE l

traceVars == <<vars, l>>

Trace == ndJsonDeserialize(IOEnv.JSON)

TraceInit ==
    /\ Init
    /\ mode = Trace[1].mode
    /\ l = 1

StepMatches(ev) ==
    CASE ev.action = "IssueJwt" ->
            /\ IssueJwt(ev.user, ev.jti)
      [] ev.action = "ValidateJwt" ->
            /\ \E tok \in issuedJwts :
                   /\ tok.jti = ev.jti
                   /\ tok.user = ev.user
                   /\ ValidateJwt(tok)
                   /\ (dbAvailable /\ JwtShouldBeValid(tok)) = ev.expectedValid
      [] ev.action = "LogoutRevokeJwt" ->
            /\ \E tok \in issuedJwts :
                   /\ tok.jti = ev.jti
                   /\ LogoutRevokeJwt(tok)
      [] ev.action = "ChangePasswordBump" ->
            /\ ChangePasswordBump(ev.user)
      [] ev.action = "DeleteAccount" ->
            /\ DeleteAccount(ev.user)
      [] ev.action = "ValkeyRestartOrEvict" ->
            /\ ValkeyRestartOrEvict
      [] ev.action = "ToggleDbOutage" ->
            /\ ToggleDbOutage
      [] ev.action = "ConsumeResetTokenAtomic" ->
            /\ ConsumeResetTokenAtomic(ev.token)
      [] ev.action = "CropQuotaAcquireAndCheck" ->
            /\ CropQuotaAcquireAndCheck(ev.worker, ev.user, ev.kind)
      [] ev.action = "CropQuotaCommit" ->
            /\ CropQuotaCommit(ev.worker)
      [] ev.action = "ConnQuotaAcquireAndCheck" ->
            /\ ConnQuotaAcquireAndCheck(ev.worker, ev.user)
      [] ev.action = "ConnQuotaCommit" ->
            /\ ConnQuotaCommit(ev.worker)
      [] ev.action = "RevokeMcpToken" ->
            /\ RevokeMcpToken(ev.token)
            /\ ~mcpTokenActive'[ev.token]
      [] ev.action = "McpRequest" ->
            /\ McpRequest(ev.token, ev.kind)
            /\ ~readScopeMutated'
            /\ ~deviceKeyLeaked'
            /\ ~revokedMcpAccepted'
      [] ev.action = "AdvanceClock" ->
            /\ AdvanceClock
      [] OTHER -> FALSE

TraceStep ==
    /\ l <= Len(Trace)
    /\ StepMatches(Trace[l])
    /\ l' = l + 1

TraceDone ==
    /\ l > Len(Trace)
    /\ UNCHANGED traceVars

TraceNext == TraceStep \/ TraceDone

TraceSpec == TraceInit /\ [][TraceNext]_traceVars

=============================================================================
