package ai

import (
	"context"
	"sync"
	"testing"
	"time"

	"github.com/SmartPotTech/SmartPot-API-Go/internal/actuators"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/cache"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/commands"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/config"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/crops"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/notifications"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/platform/events"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/readings"
	"go.mongodb.org/mongo-driver/bson/primitive"
)

// Comprueba que si la clave ai-eval ya existe en caché, OnReading descarta la evaluación
// de inmediato sin consultar la base de datos ni adquirir el semáforo.
func TestAgentEarlyIntervalSkip(t *testing.T) {
	store := cache.NewStore(nil)
	cropID := "507f1f77bcf86cd799439011"
	store.Put("ai-eval:"+cropID, "active", time.Minute)

	client := NewClient(config.AI{Enabled: true, Token: "test-token-long-enough-32-chars-long", BaseURL: "http://127.0.0.1:8000"}, store, time.Now)
	agent := NewAutomationAgent(nil, nil, nil, store, client, nil, time.Minute, time.Hour)

	// Disparar OnReading para un cultivo en cooldown
	event := readings.ReadingRecordedEvent{
		CropID: cropID,
		Reading: readings.Reading{
			Measures: readings.Measures{},
		},
	}

	// No debe bloquearse ni causar pánico por tener cropsSvc en nil
	agent.OnReading(event)
}

// Comprueba que cuando el semáforo de 32 slots está saturado, una nueva evaluación
// se descarta de forma no bloqueante.
func TestAgentSemaphoreLimitsConcurrency(t *testing.T) {
	store := cache.NewStore(nil)
	client := NewClient(config.AI{Enabled: true, Token: "test-token-long-enough-32-chars-long", BaseURL: "http://127.0.0.1:8000"}, store, time.Now)
	agent := NewAutomationAgent(nil, nil, nil, store, client, nil, time.Minute, time.Hour)

	// Llenar los 32 slots del semáforo
	for i := 0; i < 32; i++ {
		agent.sem <- struct{}{}
	}

	cropID := "507f1f77bcf86cd799439012"
	event := readings.ReadingRecordedEvent{
		CropID: cropID,
		Reading: readings.Reading{
			Measures: readings.Measures{},
		},
	}

	// No debe bloquearse ni causar pánico por cropsSvc nil
	agent.OnReading(event)

	// Vaciar semáforo
	for i := 0; i < 32; i++ {
		<-agent.sem
	}
}

type fakeAgentCmdRepo struct {
	commands.Repository
	mu   sync.Mutex
	cmds []*commands.Command
}

func (r *fakeAgentCmdRepo) Insert(_ context.Context, c *commands.Command) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if c.ID.IsZero() {
		c.ID = primitive.NewObjectID()
	}
	cp := *c
	r.cmds = append(r.cmds, &cp)
	return nil
}

func (r *fakeAgentCmdRepo) MarkSent(_ context.Context, id primitive.ObjectID, at time.Time) (bool, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, c := range r.cmds {
		if c.ID == id && c.Status == commands.StatusPending {
			c.Status = commands.StatusSent
			c.SentAt = &at
			return true, nil
		}
	}
	return false, nil
}

func (r *fakeAgentCmdRepo) Complete(_ context.Context, id primitive.ObjectID, status commands.Status, msg string, at time.Time) (*commands.Command, bool, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, c := range r.cmds {
		if c.ID == id && (c.Status == commands.StatusPending || c.Status == commands.StatusSent) {
			c.Status = status
			c.Message = msg
			c.CompletedAt = &at
			cp := *c
			return &cp, true, nil
		}
	}
	return nil, false, nil
}

func (r *fakeAgentCmdRepo) ExistsInFlight(_ context.Context, _ primitive.ObjectID) (bool, error) {
	return false, nil
}

func (r *fakeAgentCmdRepo) FindByIDAndCrop(_ context.Context, id, cropID primitive.ObjectID) (*commands.Command, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, c := range r.cmds {
		if c.ID == id && c.CropID == cropID {
			cp := *c
			return &cp, nil
		}
	}
	return nil, nil
}

func (r *fakeAgentCmdRepo) CountRecentAgentActivations(_ context.Context, cropID primitive.ObjectID,
	actuatorType actuators.Type, since time.Time) (int64, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	var n int64
	for _, c := range r.cmds {
		if c.CropID == cropID && c.ActuatorType == actuatorType &&
			c.Source == commands.SourceAgent && c.Action == commands.Activate &&
			(c.Status == commands.StatusPending || c.Status == commands.StatusSent || c.Status == commands.StatusExecuted) &&
			c.CreatedAt.After(since) {
			n++
		}
	}
	return n, nil
}

type fakeAgentActuators struct {
	actuator *actuators.Actuator
}

func (f *fakeAgentActuators) GetForCrop(context.Context, string, string) (*actuators.Actuator, error) {
	return f.actuator, nil
}
func (f *fakeAgentActuators) FindByType(context.Context, string, actuators.Type) (*actuators.Actuator, error) {
	return f.actuator, nil
}
func (f *fakeAgentActuators) UpdateState(context.Context, string, bool, *time.Time) {}

type fakeAgentCrops struct{ crop *crops.Crop }

func (f fakeAgentCrops) GetOwned(context.Context, string, string) (*crops.Crop, error) {
	return f.crop, nil
}
func (f fakeAgentCrops) Find(context.Context, string) (*crops.Crop, error) { return f.crop, nil }
func (f fakeAgentCrops) List(context.Context, string) ([]crops.Crop, error) {
	return []crops.Crop{*f.crop}, nil
}

type fakeAgentPub struct {
	enabled bool
	ok      bool
	sent    int
}

func (p *fakeAgentPub) IsEnabled() bool { return p.enabled }
func (p *fakeAgentPub) PublishCommand(string, string) bool {
	p.sent++
	return p.ok
}

type fakeAgentNotifRepo struct{ notifications.Repository }

func (fakeAgentNotifRepo) Insert(context.Context, *notifications.Notification) error { return nil }

type fakeCmdNotifier struct{}

func (fakeCmdNotifier) NotifyOnce(context.Context, string, time.Duration, string, string,
	notifications.Type, string, string) (bool, error) {
	return true, nil
}

func TestAgentChemicalBudgetSurvivesCacheRestartAndSkipsFailedDispatch(t *testing.T) {
	now := time.Unix(1_700_000_000, 0)
	crop := &crops.Crop{
		ID:                primitive.NewObjectID(),
		OwnerID:           primitive.NewObjectID(),
		Name:              "Basil",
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
		Actions: []Action{{
			Actuator:        "PH_DOSER",
			Action:          "ACTIVATE",
			DurationSeconds: &dur,
			Reason:          "High pH",
		}},
	}

	// 1. Mientras el broker está deshabilitado, no se consume presupuesto ni enfriamiento (H13).
	agent.act(context.Background(), crop, insight)
	if len(cmdRepo.cmds) != 0 {
		t.Fatalf("expected 0 commands when publisher disabled, got %d", len(cmdRepo.cmds))
	}

	// 2. Habilitar el broker: las 3 dosis diarias permitidas deben enviarse sin haber perdido el cooldown.
	pub.enabled = true
	pub.ok = true
	for i := 1; i <= dailyChemicalLimit; i++ {
		// Simular paso del enfriamiento entre dosis válidas dentro de 24 h.
		if i > 1 {
			store.Delete("agent:" + crop.HexID() + ":PH_DOSER:ACTIVATE")
		}
		agent.act(context.Background(), crop, insight)
		if pub.sent != i {
			t.Fatalf("dose %d should have been dispatched (got total sent=%d)", i, pub.sent)
		}
	}

	// 3. Simular reinicio completo de Valkey (caché nueva vacía) dentro de las mismas 24 h (H13).
	// El presupuesto persistente en PostgreSQL debe bloquear la cuarta dosis.
	agent.cache = cache.NewStore(nil)
	agent.act(context.Background(), crop, insight)
	if pub.sent != dailyChemicalLimit {
		t.Fatalf("chemical budget reset after cache restart: sent %d doses (limit=%d)", pub.sent, dailyChemicalLimit)
	}
}
