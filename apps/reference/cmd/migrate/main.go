// Command migrate applies pending schema changes and exits.
package main

import (
	"context"
	"os"
	"time"

	"kyrn.local/reference/internal/runtime"
	"kyrn.local/reference/internal/store"
	"kyrn.local/reference/migrations"
)

func main() {
	log := runtime.Logger("migrate")
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	conn, err := runtime.Connect(ctx)
	for ; err != nil && ctx.Err() == nil; conn, err = runtime.Connect(ctx) {
		log.Warn("database is not reachable yet")
		time.Sleep(2 * time.Second)
	}
	if err != nil {
		log.Error("could not connect", "error", err.Error())
		os.Exit(1)
	}
	defer conn.Close(ctx)
	applied, err := store.Migrate(ctx, conn, migrations.FS)
	if err != nil {
		log.Error("migration failed", "error", err.Error())
		os.Exit(1)
	}
	log.Info("schema is current", "applied", applied)
}
