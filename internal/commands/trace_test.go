package commands

import (
	"context"
	"testing"
	"time"

	"github.com/SmartPotTech/SmartPot-API-Go/internal/actuators"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/platform/tlatrace"
)

// TestTlaTraceCyberPhysicalCommandLoop ejecuta el ciclo completo de comandos reales
// y emite una traza NDJSON opt-in verificable contra CyberPhysicalCommandLoop_Trace.tla.
func TestTlaTraceCyberPhysicalCommandLoop(t *testing.T) {
	const traceFile = "cyber_physical_api.ndjson"
	tlatrace.Reset(traceFile)

	base := time.Unix(1_700_000_000, 0)
	now := base
	repo := newFakeCommandRepo()
	_, actuator, crop := testCommand()
	actSvc := &fakeActuators{actuator: actuator}
	pub := &fakePublisher{enabled: true, ok: true}
	svc := NewService(repo, fakeCrops{crop: crop}, actSvc, &fakeNotifier{},
		func() time.Time { return now }, time.Minute)
	svc.SetPublisher(pub)

	ctx := context.Background()
	dur := 1
	act := Activate

	// 1-2. Solicitud de usuario y publicación MQTT (PENDING -> SENT).
	cmd1, err := svc.Request(ctx, crop.OwnerID.Hex(), crop.HexID(),
		CommandRequest{ActuatorID: actuator.ID.Hex(), Action: &act, DurationSeconds: &dur})
	if err != nil || cmd1.Status != StatusSent {
		t.Fatalf("expected SENT command 1, got cmd=%+v err=%v", cmd1, err)
	}
	tlatrace.Emit(traceFile, map[string]any{
		"action": "UserRequestCommand", "actuator": "pump", "cmdAction": "ACTIVATE",
		"dur": 1, "cmdId": 1, "status": "PENDING",
	})
	tlatrace.Emit(traceFile, map[string]any{
		"action": "DispatchPublishOk", "cmdId": 1, "status": string(cmd1.Status),
	})

	// 3-4. Avanza el reloj y ExpireStale vence la orden antes del ACK tardío.
	now = base.Add(2 * time.Minute)
	tlatrace.Emit(traceFile, map[string]any{"action": "AdvanceClock", "clock": 1})
	repo.stale = []Command{*repo.commands[cmd1.ID.Hex()]}
	svc.ExpireStale(ctx)
	if got := repo.commands[cmd1.ID.Hex()].Status; got != StatusExpired {
		t.Fatalf("expected EXPIRED after timeout, got %s", got)
	}
	tlatrace.Emit(traceFile, map[string]any{"action": "ApiExpireStale", "cmdId": 1})

	// 5-6. El dispositivo ejecuta la orden y el ACK tardío reconcilia el estado del actuador (H1).
	tlatrace.Emit(traceFile, map[string]any{
		"action": "DeviceDeliverCommand", "cmdId": 1, "actuator": "pump", "hwOn": true,
	})
	svc.Acknowledge(ctx, crop.HexID(), AckMessage{ID: cmd1.ID.Hex(), Status: "EXECUTED"})
	if !actuator.IsRunning(now) {
		t.Fatal("late EXECUTED ACK must reconcile actuator to running")
	}
	tlatrace.Emit(traceFile, map[string]any{
		"action": "ApiReceiveAck", "cmdId": 1, "actuator": "pump",
		"status": string(repo.commands[cmd1.ID.Hex()].Status), "dbRunning": actuator.IsRunning(now),
	})

	// 7-10. El agente envía DEACTIVATE sobre el actuador encendido y el dispositivo confirma (H1b).
	cmd2, ok := svc.RequestFromAgent(ctx, crop, actuators.WaterPump, Deactivate, nil, "stop")
	if !ok || cmd2 == nil || cmd2.Status != StatusSent {
		t.Fatalf("expected agent DEACTIVATE SENT, got ok=%v cmd=%+v", ok, cmd2)
	}
	tlatrace.Emit(traceFile, map[string]any{
		"action": "AgentRequestCommand", "actuator": "pump", "cmdAction": "DEACTIVATE",
		"dur": 0, "cmdId": 2, "status": "PENDING",
	})
	tlatrace.Emit(traceFile, map[string]any{
		"action": "DispatchPublishOk", "cmdId": 2, "status": string(cmd2.Status),
	})
	tlatrace.Emit(traceFile, map[string]any{
		"action": "DeviceDeliverCommand", "cmdId": 2, "actuator": "pump", "hwOn": false,
	})
	svc.Acknowledge(ctx, crop.HexID(), AckMessage{ID: cmd2.ID.Hex(), Status: "EXECUTED"})
	if actuator.IsRunning(now) {
		t.Fatal("DEACTIVATE ACK must mark actuator off")
	}
	tlatrace.Emit(traceFile, map[string]any{
		"action": "ApiReceiveAck", "cmdId": 2, "actuator": "pump",
		"status": string(repo.commands[cmd2.ID.Hex()].Status), "dbRunning": actuator.IsRunning(now),
	})
}
