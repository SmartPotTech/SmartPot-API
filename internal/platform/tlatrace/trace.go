// Package tlatrace emite trazas NDJSON opcionales para validar refinamiento código ↔ TLA+.
// Sin SMARTPOT_TLA_TRACE_DIR definido no realiza I/O ni asignaciones; nunca registra secretos ni PII.
package tlatrace

import (
	"encoding/json"
	"os"
	"path/filepath"
	"sync"
)

var (
	dirOnce sync.Once
	baseDir string
	mu      sync.Mutex
)

func traceDir() string {
	dirOnce.Do(func() {
		baseDir = os.Getenv("SMARTPOT_TLA_TRACE_DIR")
	})
	return baseDir
}

// Enabled indica si la emisión de trazas TLA+ está activa en esta ejecución.
func Enabled() bool {
	return traceDir() != ""
}

// Reset limpia un archivo de traza antes de iniciar un escenario determinista de prueba.
func Reset(fileName string) {
	dir := traceDir()
	if dir == "" {
		return
	}
	mu.Lock()
	defer mu.Unlock()
	_ = os.Remove(filepath.Join(dir, fileName))
}

// Emit agrega una transición observada en formato NDJSON (solo identificadores anonimizados).
func Emit(fileName string, event map[string]any) {
	dir := traceDir()
	if dir == "" {
		return
	}
	raw, err := json.Marshal(event)
	if err != nil {
		return
	}
	mu.Lock()
	defer mu.Unlock()
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return
	}
	f, err := os.OpenFile(filepath.Join(dir, fileName), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		return
	}
	defer f.Close()
	_, _ = f.Write(append(raw, '\n'))
}
