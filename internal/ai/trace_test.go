package ai

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/SmartPotTech/SmartPot-API-Go/internal/actuators"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/cache"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/commands"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/config"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/crops"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/notifications"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/platform/events"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/platform/tlatrace"
	"go.mongodb.org/mongo-driver/bson/primitive"
)

func tlaCbState(s CircuitState) string {
	switch s {
	case StateClosed:
		return "CLOSED"
	case StateHalfOpen:
		return "HALF_OPEN"
	default:
		return "OPEN"
	}
}

// TestTlaTraceCircuitBreakerAndAgent emite trazas NDJSON reales del CircuitBreaker endurecido (H12)
// y del presupuesto químico durable (H13) para TelemetryAgentAndAIResilience_Trace.tla.
func TestTlaTraceCircuitBreakerAndAgent(t *testing.T) {
	// --- Traza 1: CircuitBreaker (pánico en HALF-OPEN + carrera de éxito obsoleto) ---
	const cbTrace = "telemetry_breaker.ndjson"
	tlatrace.Reset(cbTrace)

	now := time.Unix(1_700_000_000, 0)
	cb := NewCircuitBreaker(2, 5*time.Second, func() time.Time { return now })

	_ = cb.Execute(func() error { return errors.New("fail-1") })
	tlatrace.Emit(cbTrace, map[string]any{"mode": "BREAKER_SF", "action": "CbEnterClosed", "worker": "w1"})
	tlatrace.Emit(cbTrace, map[string]any{"mode": "BREAKER_SF", "action": "CbFinishFail", "worker": "w1", "state": tlaCbState(cb.State())})

	entered := make(chan struct{})
	release := make(chan struct{})
	done := make(chan error, 1)
	go func() {
		done <- cb.Execute(func() error {
			close(entered)
			<-release
			return nil
		})
	}()
	<-entered
	tlatrace.Emit(cbTrace, map[string]any{"mode": "BREAKER_SF", "action": "CbEnterClosed", "worker": "w1"})
	tlatrace.Emit(cbTrace, map[string]any{"mode": "BREAKER_SF", "action": "CbEnterClosed", "worker": "w2"})

	_ = cb.Execute(func() error { return errors.New("fail-2") })
	tlatrace.Emit(cbTrace, map[string]any{"mode": "BREAKER_SF", "action": "CbFinishFail", "worker": "w1", "state": tlaCbState(cb.State())})

	close(release)
	<-done
	tlatrace.Emit(cbTrace, map[string]any{"mode": "BREAKER_SF", "action": "CbFinishSuccess", "worker": "w2", "state": tlaCbState(cb.State())})

	now = now.Add(6 * time.Second)
	tlatrace.Emit(cbTrace, map[string]any{"mode": "BREAKER_SF", "action": "AdvanceClock"})
	if cb.State() != StateHalfOpen {
		t.Fatalf("expected HALF-OPEN, got %s", cb.State())
	}
	tlatrace.Emit(cbTrace, map[string]any{"mode": "BREAKER_SF", "action": "CbCooldownToHalfOpen"})

	func() {
		defer func() { _ = recover() }()
		_ = cb.Execute(func() error {
			tlatrace.Emit(cbTrace, map[string]any{"mode": "BREAKER_SF", "action": "CbEnterHalfOpen", "worker": "w1"})
			panic("probe-panic")
		})
	}()
	tlatrace.Emit(cbTrace, map[string]any{"mode": "BREAKER_SF", "action": "CbFinishPanic", "worker": "w1"})

	now = now.Add(6 * time.Second)
	tlatrace.Emit(cbTrace, map[string]any{"mode": "BREAKER_SF", "action": "AdvanceClock"})
	if cb.State() != StateHalfOpen {
		t.Fatalf("expected HALF-OPEN after panic recovery cooldown, got %s", cb.State())
	}
	tlatrace.Emit(cbTrace, map[string]any{"mode": "BREAKER_SF", "action": "CbCooldownToHalfOpen"})

	if err := cb.Execute(func() error {
		tlatrace.Emit(cbTrace, map[string]any{"mode": "BREAKER_SF", "action": "CbEnterHalfOpen", "worker": "w2"})
		return nil
	}); err != nil {
		t.Fatalf("recovery probe failed: %v", err)
	}
	tlatrace.Emit(cbTrace, map[string]any{"mode": "BREAKER_SF", "action": "CbFinishSuccess", "worker": "w2", "state": tlaCbState(cb.State())})

	// --- Traza 2: Agente autónomo + presupuesto químico durable tras reinicio de Valkey ---
	const agentTrace = "telemetry_agent.ndjson"
	tlatrace.Reset(agentTrace)

	crop := &crops.Crop{
		ID:                primitive.NewObjectID(),
		OwnerID:           primitive.NewObjectID(),
		Name:              "Mint",
		AutomationEnabled: true,
	}
	doser := &actuators.Actuator{ID: primitive.NewObjectID(), CropID: crop.ID, Type: actuators.PhDoser}
	cmdRepo := &fakeAgentCmdRepo{}
	pub := &fakeAgentPub{enabled: false, ok: false}
	cmdSvc := commands.NewService(cmdRepo, fakeAgentCrops{crop: crop}, &fakeAgentActuators{actuator: doser},
		fakeCmdNotifier{}, func() time.Time { return now }, time.Minute)
	cmdSvc.SetPublisher(pub)
	store := cache.NewStore(nil)
	notifSvc := notifications.NewService(fakeAgentNotifRepo{}, store, events.NewBus(), func() time.Time { return now })
	client := NewClient(config.AI{Enabled: true, Token: "test-token", BaseURL: "http://127.0.0.1:8000"}, store, func() time.Time { return now })
	agent := NewAutomationAgent(nil, cmdSvc, notifSvc, store, client, nil, time.Minute, time.Hour)

	dur := 3
	insight := &InsightResponse{
		Actions: []Action{{Actuator: "PH_DOSER", Action: "ACTIVATE", DurationSeconds: &dur, Reason: "High pH"}},
	}

	agent.act(context.Background(), crop, insight)
	tlatrace.Emit(agentTrace, map[string]any{"mode": "AGENT_DOSING", "action": "AgentChemicalDose", "dispatchOk": false, "doses": pub.sent})

	pub.enabled, pub.ok = true, true
	agent.act(context.Background(), crop, insight)
	tlatrace.Emit(agentTrace, map[string]any{"mode": "AGENT_DOSING", "action": "AgentChemicalDose", "dispatchOk": true, "doses": pub.sent})

	store.Delete("agent:" + crop.HexID() + ":PH_DOSER:ACTIVATE")
	agent.act(context.Background(), crop, insight)
	tlatrace.Emit(agentTrace, map[string]any{"mode": "AGENT_DOSING", "action": "AgentChemicalDose", "dispatchOk": true, "doses": pub.sent})

	// Reinicio completo de Valkey; el conteo en PostgreSQL sigue vigente.
	agent.cache = cache.NewStore(nil)
	tlatrace.Emit(agentTrace, map[string]any{"mode": "AGENT_DOSING", "action": "AgentValkeyRestart"})

	agent.act(context.Background(), crop, insight)
	tlatrace.Emit(agentTrace, map[string]any{"mode": "AGENT_DOSING", "action": "AgentChemicalDose", "dispatchOk": true, "doses": pub.sent})

	agent.cache = cache.NewStore(nil)
	agent.act(context.Background(), crop, insight)
	if pub.sent != dailyChemicalLimit {
		t.Fatalf("expected budget capped at %d, got %d", dailyChemicalLimit, pub.sent)
	}
	tlatrace.Emit(agentTrace, map[string]any{"mode": "AGENT_DOSING", "action": "AiEvaluateSafetyGuards", "resting": true, "phZero": true})
}
