package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func writeBackendModule(t *testing.T, dir string) {
	t.Helper()
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "go.mod"), []byte("module sendcopy-backend\n\ngo 1.26.0\n"), 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestResolveDBPath(t *testing.T) {
	t.Setenv("DB_PATH", "")
	t.Setenv("NODE_ENV", "")

	root := t.TempDir()
	backendDir := filepath.Join(root, "backend")
	writeBackendModule(t, backendDir)

	t.Chdir(root)
	if got, want := resolveDBPath(), filepath.Join(backendDir, "sendcopy.db"); got != want {
		t.Fatalf("from repo root: got %q want %q", got, want)
	}

	t.Chdir(backendDir)
	if got, want := resolveDBPath(), filepath.Join(backendDir, "sendcopy.db"); got != want {
		t.Fatalf("from backend dir: got %q want %q", got, want)
	}

	custom := filepath.Join(root, "custom.db")
	t.Setenv("DB_PATH", custom)
	if got := resolveDBPath(); got != custom {
		t.Fatalf("DB_PATH override: got %q want %q", got, custom)
	}

	t.Setenv("DB_PATH", "")
	t.Setenv("NODE_ENV", "production")
	if got, want := resolveDBPath(), "/data/sendcopy.db"; got != want {
		t.Fatalf("production: got %q want %q", got, want)
	}
}

// The loader takes everything behind the equals sign as the value.
func TestEnvExampleWorksWithoutItsCommentSigns(t *testing.T) {
	data, err := os.ReadFile(".env.example")
	if err != nil {
		t.Fatal(err)
	}
	var lines []string
	for _, line := range strings.Split(string(data), "\n") {
		name, _, isSetting := strings.Cut(strings.TrimPrefix(line, "# "), "=")
		if isSetting && name == strings.ToUpper(name) {
			t.Setenv(name, "")
			os.Unsetenv(name)
			lines = append(lines, strings.TrimPrefix(line, "# "))
		}
	}
	t.Chdir(t.TempDir())
	if err := os.WriteFile(".env", []byte(strings.Join(lines, "\n")), 0o600); err != nil {
		t.Fatal(err)
	}
	loadDotEnv()
	for name, want := range map[string]string{"PORT": "3000", "HOST": "0.0.0.0", "NODE_ENV": "production", "DB_PATH": "./sendcopy.db", "ADMIN_TOKEN": ""} {
		if got, set := os.LookupEnv(name); !set || got != want {
			t.Errorf("%s: %q (set: %v) instead of %q", name, got, set, want)
		}
	}
}
