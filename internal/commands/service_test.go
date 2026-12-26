package commands

import (
	"context"
	"errors"
	"sync"
	"testing"
	"time"

	"github.com/SmartPotTech/SmartPot-API-Go/internal/actuators"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/crops"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/notifications"
	"github.com/SmartPotTech/SmartPot-API-Go/internal/platform/apperr"
	"go.mongodb.org/mongo-driver/bson/primitive"
)

// fakeCommandRepo imita las transiciones condicionales de PostgreSQL.
type fakeCommandRepo struct {
	mu        sync.Mutex
	commands  map[string]*Command
	insertErr error
	stale     []Command
}

func newFakeCommandRepo() *fakeCommandRepo {
	return &fakeCommandRepo{commands: make(map[string]*Command)}
}

func (r *fakeCommandRepo) Insert(_ context.Context, c *Command) error {
	if r.insertErr != nil {
		return r.insertErr
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if c.ID.IsZero() {
		c.ID = primitive.NewObjectID()
	}
	copy := *c
	r.commands[c.ID.Hex()] = &copy
	return nil
}

func (r *fakeCommandRepo) MarkSent(_ context.Context, id primitive.ObjectID, at time.Time) (bool, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	c, ok := r.commands[id.Hex()]
	if !ok || c.Status != StatusPending {
		return false, nil
	}
	c.Status = StatusSent
	c.SentAt = &at
	return true, nil
}

func (r *fakeCommandRepo) Complete(_ context.Context, id primitive.ObjectID, status Status, message string, at time.Time) (*Command, bool, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	c, ok := r.commands[id.Hex()]
	if !ok || (c.Status != StatusPending && c.Status != StatusSent) {
		return nil, false, nil
	}
	c.Status = status
	c.Message = message
	c.CompletedAt = &at
	copy := *c
	return &copy, true, nil
}

func (r *fakeCommandRepo) Expire(_ context.Context, id primitive.ObjectID, message string, at time.Time) (*Command, bool, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	c, ok := r.commands[id.Hex()]
	if !ok || (c.Status != StatusPending && c.Status != StatusSent) {
		return nil, false, nil
	}
	c.Status = StatusExpired
	c.Message = message
	c.CompletedAt = &at
	copy := *c
	return &copy, true, nil
}

func (r *fakeCommandRepo) Save(_ context.Context, c *Command) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	copy := *c
	r.commands[c.ID.Hex()] = &copy
	return nil
}

func (r *fakeCommandRepo) ListByCrop(context.Context, primitive.ObjectID, int) ([]Command, error) {
	return nil, nil
}
func (r *fakeCommandRepo) ListByCrops(context.Context, []primitive.ObjectID, int) ([]Command, error) {
	return nil, nil
}
func (r *fakeCommandRepo) CountByCropsSince(context.Context, []primitive.ObjectID, time.Time) (int64, error) {
	return 0, nil
}
func (r *fakeCommandRepo) CountRecentAgentActivations(context.Context, primitive.ObjectID, actuators.Type, time.Time) (int64, error) {
	return 0, nil
}
func (r *fakeCommandRepo) FindByIDAndCrop(_ context.Context, id, cropID primitive.ObjectID) (*Command, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	c, ok := r.commands[id.Hex()]
	if !ok || c.CropID != cropID {
		return nil, nil
	}
	copy := *c
	return &copy, nil
}
func (r *fakeCommandRepo) FindStaleSent(context.Context, time.Time) ([]Command, error) {
	return r.stale, nil
}
func (r *fakeCommandRepo) ExistsInFlight(context.Context, primitive.ObjectID) (bool, error) {
	return false, nil
}
func (r *fakeCommandRepo) DeleteByCrop(context.Context, primitive.ObjectID) error { return nil }
func (r *fakeCommandRepo) DeleteOlderThan(context.Context, time.Time) (int64, error) {
	return 0, nil
}

type fakeCrops struct {
	crop *crops.Crop
	err  error
}

func (f fakeCrops) GetOwned(context.Context, string, string) (*crops.Crop, error) {
	return f.crop, f.err
}
func (f fakeCrops) Find(context.Context, string) (*crops.Crop, error) { return f.crop, f.err }
func (f fakeCrops) List(context.Context, string) ([]crops.Crop, error) {
	if f.crop == nil {
		return nil, f.err
	}
	return []crops.Crop{*f.crop}, f.err
}

type fakeActuators struct {
	actuator   *actuators.Actuator
	err        error
	updates    int
	lastActive bool
	lastUntil  *time.Time
}

func (f *fakeActuators) GetForCrop(context.Context, string, string) (*actuators.Actuator, error) {
	return f.actuator, f.err
}
func (f *fakeActuators) FindByType(context.Context, string, actuators.Type) (*actuators.Actuator, error) {
	return f.actuator, f.err
}
func (f *fakeActuators) UpdateState(_ context.Context, _ string, active bool, runningUntil *time.Time) {
	f.updates++
	f.lastActive = active
	f.lastUntil = runningUntil
	if f.actuator != nil {
		f.actuator.Active = active
		f.actuator.RunningUntil = runningUntil
	}
}

type fakeNotifier struct{ calls int }

func (f *fakeNotifier) NotifyOnce(context.Context, string, time.Duration, string, string,
	notifications.Type, string, string) (bool, error) {
	f.calls++
	return true, nil
}

type fakePublisher struct {
	enabled bool
	sent    int
	ok      bool
}

func (f *fakePublisher) IsEnabled() bool { return f.enabled }
func (f *fakePublisher) PublishCommand(string, string) bool {
	f.sent++
	return f.ok
}

func testCommand() (*Command, *actuators.Actuator, *crops.Crop) {
	crop := &crops.Crop{ID: primitive.NewObjectID(), OwnerID: primitive.NewObjectID(), Name: "Lettuce"}
	actuator := &actuators.Actuator{ID: primitive.NewObjectID(), CropID: crop.ID, Type: actuators.WaterPump}
	cmd := &Command{ID: primitive.NewObjectID(), CropID: crop.ID, ActuatorID: actuator.ID,
		ActuatorType: actuators.WaterPump, Action: Activate, Status: StatusPending, Source: SourceUser}
	return cmd, actuator, crop
}

func TestRequestMapsInFlightIndexViolationToConflict(t *testing.T) {
	repo := newFakeCommandRepo()
	repo.insertErr = ErrInFlight
	_, actuator, crop := testCommand()
	action := Activate
	svc := NewService(repo, fakeCrops{crop: crop}, &fakeActuators{actuator: actuator}, &fakeNotifier{},
		time.Now, time.Minute)
	svc.SetPublisher(&fakePublisher{enabled: true, ok: true})

	_, err := svc.Request(context.Background(), crop.OwnerID.Hex(), crop.HexID(),
		CommandRequest{ActuatorID: actuator.ID.Hex(), Action: &action})
	var apiErr *apperr.Error
	if !errors.As(err, &apiErr) || apiErr.Status != 409 {
		t.Fatalf("expected 409 Conflict, got %v", err)
	}
}

func TestDispatchDoesNotOverwriteFastACK(t *testing.T) {
	repo := newFakeCommandRepo()
	cmd, actuator, crop := testCommand()
	repo.commands[cmd.ID.Hex()] = cmd
	notifier := &fakeNotifier{}
	actuatorsSvc := &fakeActuators{actuator: actuator}
	svc := NewService(repo, fakeCrops{crop: crop}, actuatorsSvc, notifier, time.Now, time.Minute)
	publisher := &fakePublisher{enabled: true, ok: true}
	svc.SetPublisher(publisher)

	// El dispositivo confirma antes de que dispatch termine de publicar.
	svc.Acknowledge(context.Background(), crop.HexID(), AckMessage{ID: cmd.ID.Hex(), Status: "EXECUTED"})
	sent, err := svc.dispatch(context.Background(), cmd)
	if err != nil {
		t.Fatalf("dispatch: %v", err)
	}
	if sent == nil || sent.Status != StatusExecuted {
		t.Fatalf("dispatch overwrote the terminal state: %+v", sent)
	}
	if sent.SentAt != nil {
		t.Fatal("dispatch must not write sent_at over an already completed command")
	}
	if actuatorsSvc.updates != 1 {
		t.Fatalf("actuator state should be updated exactly once, got %d", actuatorsSvc.updates)
	}
}

func TestExpireStaleNeverOverwritesTerminalState(t *testing.T) {
	repo := newFakeCommandRepo()
	cmd, actuator, crop := testCommand()
	cmd.Status = StatusExecuted
	repo.commands[cmd.ID.Hex()] = cmd
	repo.stale = []Command{*cmd}
	notifier := &fakeNotifier{}
	svc := NewService(repo, fakeCrops{crop: crop}, &fakeActuators{actuator: actuator}, notifier,
		time.Now, time.Minute)

	svc.ExpireStale(context.Background())
	if got := repo.commands[cmd.ID.Hex()].Status; got != StatusExecuted {
		t.Fatalf("terminal state was overwritten: %s", got)
	}
	if notifier.calls != 0 {
		t.Fatalf("a command already closed must not notify, got %d", notifier.calls)
	}
}

func TestExpireStaleClosesPendingAndNotifies(t *testing.T) {
	repo := newFakeCommandRepo()
	cmd, actuator, crop := testCommand()
	cmd.Status = StatusPending
	repo.commands[cmd.ID.Hex()] = cmd
	repo.stale = []Command{*cmd}
	notifier := &fakeNotifier{}
	svc := NewService(repo, fakeCrops{crop: crop}, &fakeActuators{actuator: actuator}, notifier,
		time.Now, time.Minute)

	svc.ExpireStale(context.Background())
	got := repo.commands[cmd.ID.Hex()]
	if got.Status != StatusExpired || got.CompletedAt == nil {
		t.Fatalf("PENDING command should expire and free the actuator: %+v", got)
	}
	if notifier.calls != 1 {
		t.Fatalf("expiration should notify once, got %d", notifier.calls)
	}
}

func TestRequestBulkReportsInFlightAsSkipped(t *testing.T) {
	repo := newFakeCommandRepo()
	repo.insertErr = ErrInFlight
	_, actuator, crop := testCommand()
	action := Activate
	svc := NewService(repo, fakeCrops{crop: crop}, &fakeActuators{actuator: actuator}, &fakeNotifier{},
		time.Now, time.Minute)
	svc.SetPublisher(&fakePublisher{enabled: true, ok: true})

	res, err := svc.RequestBulk(context.Background(), crop.OwnerID.Hex(),
		BulkCommandRequest{CropIds: []string{crop.HexID()}, ActuatorType: &actuator.Type, Action: &action})
	if err != nil {
		t.Fatalf("bulk request: %v", err)
	}
	if res.Skipped != 1 || res.Results[0].Status != "SKIPPED" {
		t.Fatalf("in-flight actuator should be skipped, got %+v", res)
	}
}

func TestAcknowledgeIgnoresCommandFromAnotherCrop(t *testing.T) {
	repo := newFakeCommandRepo()
	cmd, actuator, crop := testCommand()
	repo.commands[cmd.ID.Hex()] = cmd
	actuatorsSvc := &fakeActuators{actuator: actuator}
	notifier := &fakeNotifier{}
	svc := NewService(repo, fakeCrops{crop: crop}, actuatorsSvc, notifier, time.Now, time.Minute)

	otherCrop := primitive.NewObjectID().Hex()
	svc.Acknowledge(context.Background(), otherCrop, AckMessage{ID: cmd.ID.Hex(), Status: "EXECUTED"})

	if got := repo.commands[cmd.ID.Hex()].Status; got != StatusPending {
		t.Fatalf("an ACK from another crop must not change the command: %s", got)
	}
	if actuatorsSvc.updates != 0 {
		t.Fatalf("an ACK from another crop must not change the actuator: %d updates", actuatorsSvc.updates)
	}
	if notifier.calls != 0 {
		t.Fatalf("an ACK from another crop must not notify: %d notices", notifier.calls)
	}
}

func TestBulkCommandValidationRejectsExplicitEmptyCropIDs(t *testing.T) {
	actuatorType := actuators.WaterPump
	action := Activate

	if fields := (BulkCommandRequest{
		CropIds:      nil,
		ActuatorType: &actuatorType,
		Action:       &action,
	}).Validate(); len(fields) != 0 {
		t.Fatalf("omitted cropIds (all active crops) should validate cleanly, got %v", fields)
	}

	if fields := (BulkCommandRequest{
		CropIds:      []string{},
		ActuatorType: &actuatorType,
		Action:       &action,
	}).Validate(); fields["cropIds"] == "" {
		t.Fatalf("explicit empty cropIds slice should fail validation, got %v", fields)
	}
}

func TestRequestFromAgentActivatesOffAndDeactivatesRunning(t *testing.T) {
	now := time.Unix(1_700_000_000, 0)
	repo := newFakeCommandRepo()
	_, actuator, crop := testCommand()
	actuator.Active = false
	actuator.RunningUntil = nil
	pub := &fakePublisher{enabled: true, ok: true}
	svc := NewService(repo, fakeCrops{crop: crop}, &fakeActuators{actuator: actuator}, &fakeNotifier{},
		func() time.Time { return now }, time.Minute)
	svc.SetPublisher(pub)

	// Con el actuador apagado, ACTIVATE debe enviarse y DEACTIVATE omitirse (H1b).
	dur := 15
	cmd, ok := svc.RequestFromAgent(context.Background(), crop, actuators.WaterPump, Activate, &dur, "dry")
	if !ok || cmd == nil || cmd.Status != StatusSent {
		t.Fatalf("agent ACTIVATE on idle actuator should dispatch, got ok=%v cmd=%+v", ok, cmd)
	}
	if _, ok := svc.RequestFromAgent(context.Background(), crop, actuators.WaterPump, Deactivate, nil, "idle"); ok {
		t.Fatal("agent DEACTIVATE on idle actuator must be skipped")
	}

	// Con el actuador encendido, DEACTIVATE debe enviarse y ACTIVATE omitirse.
	until := now.Add(5 * time.Minute)
	actuator.RunningUntil = &until
	if _, ok := svc.RequestFromAgent(context.Background(), crop, actuators.WaterPump, Activate, &dur, "dup"); ok {
		t.Fatal("agent ACTIVATE on running actuator must be skipped")
	}
	cmd, ok = svc.RequestFromAgent(context.Background(), crop, actuators.WaterPump, Deactivate, nil, "stop")
	if !ok || cmd == nil || cmd.Status != StatusSent {
		t.Fatalf("agent DEACTIVATE on running actuator should dispatch, got ok=%v cmd=%+v", ok, cmd)
	}
}

func TestAcknowledgeReconcilesLateExpiredActivationMonotonically(t *testing.T) {
	now := time.Unix(1_700_000_000, 0)
	repo := newFakeCommandRepo()
	cmd1, actuator, crop := testCommand()
	shortDur := 10
	cmd1.DurationSeconds = &shortDur
	cmd1.Status = StatusExpired
	repo.commands[cmd1.ID.Hex()] = cmd1

	actSvc := &fakeActuators{actuator: actuator}
	svc := NewService(repo, fakeCrops{crop: crop}, actSvc, &fakeNotifier{},
		func() time.Time { return now }, time.Minute)

	// 1. ACK EXECUTED tardío de un ACTIVATE ya EXPIRED: mantiene EXPIRED (inmutable) y reconcilia el actuador (H1).
	svc.Acknowledge(context.Background(), crop.HexID(), AckMessage{ID: cmd1.ID.Hex(), Status: "EXECUTED"})
	if got := repo.commands[cmd1.ID.Hex()].Status; got != StatusExpired {
		t.Fatalf("expired command status must stay immutable, got %s", got)
	}
	if !actuator.IsRunning(now) || actuator.RunningUntil == nil || !actuator.RunningUntil.Equal(now.Add(10*time.Second)) {
		t.Fatalf("late EXECUTED ACK must mark actuator running until +10s, got active=%v until=%v",
			actuator.Active, actuator.RunningUntil)
	}

	// 2. Un duplicado tardío de corta duración nunca debe acortar una activación posterior más larga (traza TLC de 15 pasos).
	longerUntil := now.Add(3600 * time.Second)
	actuator.RunningUntil = &longerUntil
	prevUpdates := actSvc.updates
	svc.Acknowledge(context.Background(), crop.HexID(), AckMessage{ID: cmd1.ID.Hex(), Status: "EXECUTED"})
	if actSvc.updates != prevUpdates || !actuator.RunningUntil.Equal(longerUntil) {
		t.Fatalf("stale shorter late ACK must not shorten running_until, got %v (updates=%d)",
			actuator.RunningUntil, actSvc.updates)
	}
}

func TestAcknowledgeCapsCriticalActuatorWithoutDurationTo3600s(t *testing.T) {
	now := time.Unix(1_700_000_000, 0)
	repo := newFakeCommandRepo()
	cmd, actuator, crop := testCommand()
	cmd.DurationSeconds = nil
	cmd.Status = StatusSent
	repo.commands[cmd.ID.Hex()] = cmd

	actSvc := &fakeActuators{actuator: actuator}
	svc := NewService(repo, fakeCrops{crop: crop}, actSvc, &fakeNotifier{},
		func() time.Time { return now }, time.Minute)

	// La bomba sin duración se acota a 3600 s en firmware (safety.rs); la API debe reflejar el mismo límite (H2).
	svc.Acknowledge(context.Background(), crop.HexID(), AckMessage{ID: cmd.ID.Hex(), Status: "EXECUTED"})
	if actuator.Active {
		t.Fatal("critical actuator with nil duration must not stay active=true indefinitely")
	}
	if actuator.RunningUntil == nil || !actuator.RunningUntil.Equal(now.Add(3600*time.Second)) {
		t.Fatalf("critical actuator with nil duration must cap running_until to +3600s, got %v", actuator.RunningUntil)
	}
}
