package feed

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"github.com/notbobutah/agentic-pipeline/internal/config"
	"github.com/notbobutah/agentic-pipeline/internal/event"
	"github.com/notbobutah/agentic-pipeline/internal/work"
)

// An item with no plans, repos or agent runs (submitted, then rejected
// before planning) must publish empty arrays, never null: the /pipeline page
// maps over them.
func TestEmptyListsAreArraysNotNull(t *testing.T) {
	ctx := context.Background()
	wd, _ := os.Getwd()
	root := filepath.Join(wd, "..", "..")
	cfg, err := config.Load(filepath.Join(root, "demo/config.yaml"), root)
	if err != nil {
		t.Fatal(err)
	}
	cfg.StateDir = t.TempDir()
	cat, err := event.LoadCatalog(filepath.Join(root, "demo/catalog.yaml"))
	if err != nil {
		t.Fatal(err)
	}
	st, err := event.Open(filepath.Join(cfg.StateDir, "events.db"), cat)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	card := &work.Card{Key: "EMPTY-1", IssueType: "Story", Summary: "nothing yet", Assignee: cfg.AgentUser, Sponsor: "rob"}
	if _, err := work.SubmitCard(ctx, st, cfg, card); err != nil {
		t.Fatal(err)
	}

	dir := t.TempDir()
	if _, err := Build(ctx, st, cfg, Pipeline{}, dir); err != nil {
		t.Fatal(err)
	}
	var cf map[string]any
	readJSON(t, filepath.Join(dir, "cards/EMPTY-1.json"), &cf)
	for _, k := range []string{"repos", "guidance", "plans", "events", "telemetry"} {
		if _, ok := cf[k].([]any); !ok {
			t.Errorf("card file %q = %v, want an array", k, cf[k])
		}
	}
	c := cf["card"].(map[string]any)
	for _, k := range []string{"components", "acceptanceCriteria"} {
		if _, ok := c[k].([]any); !ok {
			t.Errorf("card %q = %v, want an array", k, c[k])
		}
	}
	var idx struct{ Cards []map[string]any }
	readJSON(t, filepath.Join(dir, "index.json"), &idx)
	if _, ok := idx.Cards[0]["components"].([]any); !ok {
		t.Errorf("index components = %v, want an array", idx.Cards[0]["components"])
	}
}

func readJSON(t *testing.T, path string, v any) {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(b, v); err != nil {
		t.Fatal(err)
	}
}
