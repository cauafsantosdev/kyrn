//go:build integration

package store_test

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"regexp"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
)

// These tests migrate, truncate and drop. They may only touch a server that
// was started for exactly this run. tests/app.sh provides one:
//
//	KYRN_TEST_ADDR     loopback address of the disposable server
//	KYRN_TEST_RUN      random ID of the run, 32 hexadecimal digits
//	KYRN_TEST_SECRETS  private directory with <role>-password files
//
// The server itself must confirm the ID through the setting kyrn.test_run,
// which only whoever starts the server can define, and the database must be
// named after the run and still be empty.
type target struct{ addr, run, secrets string }

var runPattern = regexp.MustCompile(`^[0-9a-f]{32}$`)

func (t target) config(role string) *pgx.ConnConfig {
	// The configuration is built field by field so that no error can quote a password.
	cfg := must(pgx.ParseConfig(fmt.Sprintf("postgres://%s/kyrn_test_%s?sslmode=disable&connect_timeout=5", t.addr, t.run)))
	cfg.User = "kyrn_" + role
	cfg.Password = string(must(os.ReadFile(filepath.Join(t.secrets, role+"-password"))))
	return cfg
}

func (t target) pool(role string, size int32) *pgxpool.Pool {
	cfg := must(pgxpool.ParseConfig(fmt.Sprintf("postgres://%s/kyrn_test_%s?sslmode=disable", t.addr, t.run)))
	cfg.ConnConfig = t.config(role)
	cfg.MaxConns = size
	return must(pgxpool.NewWithConfig(ctx, cfg))
}

// ownedTarget proves ownership over a session that cannot write.
func ownedTarget(ctx context.Context) (target, error) {
	t := target{os.Getenv("KYRN_TEST_ADDR"), os.Getenv("KYRN_TEST_RUN"), os.Getenv("KYRN_TEST_SECRETS")}
	host, _, err := net.SplitHostPort(t.addr)
	if ip := net.ParseIP(host); err != nil || ip == nil || !ip.IsLoopback() {
		return t, errors.New("KYRN_TEST_ADDR must be a loopback address with a port; use tests/app.sh")
	}
	if !runPattern.MatchString(t.run) || t.secrets == "" {
		return t, errors.New("KYRN_TEST_RUN and KYRN_TEST_SECRETS are required; use tests/app.sh")
	}
	for _, role := range []string{"owner", "api", "worker"} {
		if _, err := os.Stat(filepath.Join(t.secrets, role+"-password")); err != nil {
			return t, fmt.Errorf("no password file for role %s", role)
		}
	}
	cfg := t.config("owner")
	cfg.RuntimeParams["default_transaction_read_only"] = "on"
	conn, err := pgx.ConnectConfig(ctx, cfg)
	if err != nil {
		return t, errors.New("no database of this run accepts the connection")
	}
	defer conn.Close(ctx)
	var marker string
	var objects int
	if err := conn.QueryRow(ctx, `SELECT coalesce(current_setting('kyrn.test_run', true), ''), (SELECT count(*) FROM pg_class c
		JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname <> 'information_schema' AND n.nspname !~ '^pg_')
		+ (SELECT count(*) FROM pg_namespace WHERE nspname NOT IN ('information_schema', 'public') AND nspname !~ '^pg_')`).Scan(&marker, &objects); err != nil {
		return t, errors.New("the ownership marker could not be read")
	}
	switch {
	case marker == "":
		return t, errors.New("the server carries no ownership marker of a test run")
	case marker != t.run:
		return t, errors.New("the server belongs to another test run")
	case objects != 0:
		return t, fmt.Errorf("the database is not empty (%d objects)", objects)
	}
	return t, nil
}
