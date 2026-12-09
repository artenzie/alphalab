#!/bin/sh
# Hand the engine over from the Pi to the cloud server (D2, decided 9 Dec 2026).
# Run ON THE PI, before deploy/server_setup.sh on the server:
#     sudo /home/artem/alphalab/deploy/pi_handover.sh
# It stops the Pi's timers and status page (so only one engine ever runs), waits for a running
# tick to finish, and checkpoints every database so each .db file is complete on its own.
# Nothing is deleted: the Pi keeps its copy of everything and becomes a spare.
# To undo (make the Pi the engine again): sudo /home/artem/alphalab/deploy/install.sh
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(dirname "$HERE")
if [ "$(id -u)" -ne 0 ]; then
    echo "run with sudo: sudo $HERE/pi_handover.sh" >&2
    exit 1
fi

echo "== 1/3 stopping the Pi's timers and status page"
systemctl disable --now alphalab-tick.timer alphalab-backup.timer alphalab-status.service 2>/dev/null || true

echo "== 2/3 waiting for a running tick or backup to finish"
while systemctl is-active --quiet alphalab-tick.service || systemctl is-active --quiet alphalab-backup.service; do
    sleep 5
done

echo "== 3/3 checkpointing the databases"
sudo -u artem "$REPO/venv/bin/python" - "$REPO/data" <<'EOF'
import pathlib, sqlite3, sys
for db in sorted(pathlib.Path(sys.argv[1]).glob("*.db")):
    if "-backup-" in db.name:
        continue
    conn = sqlite3.connect(db)
    busy, _, _ = conn.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()
    ok = conn.execute("PRAGMA integrity_check").fetchone()[0]
    conn.close()
    if busy or ok != "ok":
        sys.exit(f"{db.name}: checkpoint busy={busy}, integrity={ok}: stop and tell Claude")
    print(f"  {db.name}: checkpointed, integrity ok")
EOF

echo
echo "Done. The Pi's engine is stopped. Now run deploy/server_setup.sh on the server."
