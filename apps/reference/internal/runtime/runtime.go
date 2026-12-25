// Package runtime contains process configuration shared by all commands.
package runtime

import (
	"context"
	"fmt"
	"log/slog"
	"net"
	"net/url"
	"os"
	"strings"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// Version and Source are set at build time and identify the release.
var (
	Version = "dev"
	Source  = "unknown"
)

func ID() string { return Version + "+" + Source }

func Logger(component string) *slog.Logger {
	return slog.New(slog.NewJSONHandler(os.Stdout, nil)).With("component", component, "version", ID())
}

func Env(name, fallback string) string {
	if v := os.Getenv(name); v != "" {
		return v
	}
	return fallback
}

func Duration(name string, fallback, lowest, highest time.Duration) (time.Duration, error) {
	raw := os.Getenv(name)
	if raw == "" {
		return fallback, nil
	}
	d, err := time.ParseDuration(raw)
	if err != nil || d < lowest || d > highest {
		return 0, fmt.Errorf("%s must be a duration between %s and %s", name, lowest, highest)
	}
	return d, nil
}

// databaseURL reads the password from a file so that it never appears in the
// environment or in a process listing.
func databaseURL() (string, error) {
	password, err := os.ReadFile(Env("KYRN_DB_PASSWORD_FILE", "/run/secrets/database/password"))
	if err != nil {
		return "", fmt.Errorf("read database password: %w", err)
	}
	u := url.URL{
		Scheme: "postgres",
		User:   url.UserPassword(Env("KYRN_DB_USER", ""), strings.TrimSpace(string(password))),
		Host:   net.JoinHostPort(Env("KYRN_DB_HOST", "localhost"), Env("KYRN_DB_PORT", "5432")),
		Path:   Env("KYRN_DB_NAME", "kyrn"),
	}
	u.RawQuery = url.Values{"sslmode": {Env("KYRN_DB_SSLMODE", "disable")}, "connect_timeout": {"3"}}.Encode()
	return u.String(), nil
}

// Pool connects lazily: an unavailable database affects readiness, not startup.
func Pool(ctx context.Context, name string, size int32) (*pgxpool.Pool, error) {
	dsn, err := databaseURL()
	if err != nil {
		return nil, err
	}
	cfg, err := pgxpool.ParseConfig(dsn)
	if err != nil {
		return nil, fmt.Errorf("invalid database configuration") // the cause may quote the password
	}
	cfg.MaxConns = size
	cfg.MaxConnIdleTime = time.Minute
	cfg.HealthCheckPeriod = 15 * time.Second
	cfg.ConnConfig.RuntimeParams["application_name"] = name
	cfg.ConnConfig.RuntimeParams["statement_timeout"] = "5000"
	cfg.ConnConfig.RuntimeParams["idle_in_transaction_session_timeout"] = "10000"
	return pgxpool.NewWithConfig(ctx, cfg)
}

func Connect(ctx context.Context) (*pgx.Conn, error) {
	dsn, err := databaseURL()
	if err != nil {
		return nil, err
	}
	return pgx.Connect(ctx, dsn)
}
