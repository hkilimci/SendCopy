package main

import (
	"context"
	"errors"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"sendcopy-backend/internal/redact"
	"sendcopy-backend/internal/server"
	"sendcopy-backend/internal/store"
)

func loadDotEnv() {
	data, err := os.ReadFile(".env")
	if err != nil {
		return
	}
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		key, value, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		key = strings.TrimSpace(key)
		value = strings.TrimSpace(value)
		value = strings.Trim(value, `"'`)
		if key == "" {
			continue
		}
		if _, exists := os.LookupEnv(key); !exists {
			os.Setenv(key, value)
		}
	}
}

func moduleName(dir string) string {
	data, err := os.ReadFile(filepath.Join(dir, "go.mod"))
	if err != nil {
		return ""
	}
	for _, line := range strings.Split(string(data), "\n") {
		fields := strings.Fields(line)
		if len(fields) >= 2 && fields[0] == "module" {
			return fields[1]
		}
	}
	return ""
}

func findBackendDir() string {
	if wd, err := os.Getwd(); err == nil {
		for cur := wd; ; cur = filepath.Dir(cur) {
			if moduleName(cur) == "sendcopy-backend" {
				return cur
			}
			parent := filepath.Dir(cur)
			if parent == cur {
				break
			}
		}
		candidate := filepath.Join(wd, "backend")
		if moduleName(candidate) == "sendcopy-backend" {
			return candidate
		}
	}
	if exe, err := os.Executable(); err == nil {
		exeDir := filepath.Dir(exe)
		for _, candidate := range []string{exeDir, filepath.Dir(exeDir)} {
			if moduleName(candidate) == "sendcopy-backend" {
				return candidate
			}
		}
	}
	return ""
}

func resolveDBPath() string {
	if path := os.Getenv("DB_PATH"); path != "" {
		return path
	}
	if strings.EqualFold(os.Getenv("NODE_ENV"), "production") {
		return "/data/sendcopy.db"
	}
	if dir := findBackendDir(); dir != "" {
		return filepath.Join(dir, "sendcopy.db")
	}
	return "sendcopy.db"
}

func main() {
	log.SetOutput(redact.OneLine(os.Stderr))
	loadDotEnv()

	db, err := store.Open(resolveDBPath())
	if err != nil {
		log.Fatalf("[%s] Failed to open database: %v", time.Now().UTC().Format("2006-01-02T15:04:05.000Z"), err)
	}
	defer db.Close()

	port := os.Getenv("PORT")
	if port == "" {
		port = "3000"
	}
	if _, err := strconv.Atoi(port); err != nil {
		log.Printf("Invalid PORT %q, falling back to 3000", port)
		port = "3000"
	}
	host := os.Getenv("HOST")
	if host == "" {
		host = "0.0.0.0"
	}

	srv := server.New(db)
	srv.StartBackground()
	if _, err := db.ClearAllSocketIDs(); err != nil {
		log.Printf("Failed to clear stale socket ids: %v", err)
	}

	addr := net.JoinHostPort(host, port)
	httpServer := &http.Server{
		Addr:              addr,
		Handler:           srv.Handler(),
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       30 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       120 * time.Second,
		// Its stack traces need their lines.
		ErrorLog: log.New(os.Stderr, "", log.LstdFlags),
	}

	errCh := make(chan error, 1)
	go func() {
		log.Printf("[%s] SendCopy server running on %s", time.Now().UTC().Format("2006-01-02T15:04:05.000Z"), addr)
		log.Printf("Local: http://localhost:%s/health", port)
		if err := httpServer.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			errCh <- err
		}
	}()

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, os.Interrupt, syscall.SIGTERM)

	select {
	case err := <-errCh:
		log.Printf("[%s] Failed to start server on %s: %v", time.Now().UTC().Format("2006-01-02T15:04:05.000Z"), addr, err)
		os.Exit(1)
	case <-sigCh:
		log.Printf("Shutting down...")
		srv.Close()
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		if err := httpServer.Shutdown(ctx); err != nil {
			log.Printf("Shutdown error: %v", err)
			os.Exit(1)
		}
		if err := db.Close(); err != nil {
			log.Printf("Database close error: %v", err)
		}
		os.Exit(0)
	}
}
