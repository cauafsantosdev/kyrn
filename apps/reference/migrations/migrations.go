// Package migrations embeds the ordered schema changes. Files are append-only:
// an applied file must never change, and every change must keep the previous
// release working.
package migrations

import "embed"

//go:embed *.sql
var FS embed.FS
