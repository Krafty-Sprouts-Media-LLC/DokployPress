#!/bin/bash
# =============================================================================
# db-snapshot-retry-regression-test.sh
# DokployPress — Pre-upgrade snapshot retry regression check
#
# Runs the db-preupgrade-snapshot script from both compose files in a temporary
# folder and checks that a snapshot cut short (e.g. by a full disk) is never
# mistaken for a finished one. No Docker needed.
#
# Usage (from repo root):
#   bash tests/db-snapshot-retry-regression-test.sh
#
# @package DokployPress
# @since   3.3.1
# =============================================================================

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Left for the system's own temp cleanup (about 2 MB).
TMP_ROOT="$(mktemp -d)"

pass() { echo "[PASS] $*"; }
fail() { echo "[FAIL] $*"; exit 1; }

REAL_TAR="$(command -v tar)"

# A tar that leaves a cut-off archive behind, then exits with $1.
write_broken_tar() {
	cat > "${WORK_DIR}/bin/tar" <<EOF
#!/bin/sh
"${REAL_TAR}" "\$@"
head -c 1000 "\$2" > "\$2.cut"
mv "\$2.cut" "\$2"
exit $1
EOF
	chmod +x "${WORK_DIR}/bin/tar"
}

run_snapshot() { sh "${WORK_DIR}/snapshot.sh" >"${WORK_DIR}/log" 2>&1; }
run_snapshot_broken_tar() { PATH="${WORK_DIR}/bin:${PATH}" run_snapshot; }
snapshots() { find "${WORK_DIR}/backup" -name 'preupgrade-*.tar.gz'; }

for compose in docker-compose.yml blueprints/dokploypress/docker-compose.yml; do
	WORK_DIR="${TMP_ROOT}/$(dirname "${compose}")"
	mkdir -p "${WORK_DIR}/data" "${WORK_DIR}/backup" "${WORK_DIR}/bin"
	echo "10.6.18-MariaDB" > "${WORK_DIR}/data/mysql_upgrade_info"
	touch "${WORK_DIR}/data/ibdata1"
	head -c 300000 /dev/urandom > "${WORK_DIR}/data/table.ibd"

	# Take the script out of the compose file, undo Compose's $$ escaping, and
	# point it at the temporary folders.
	tr -d '\r' < "${ROOT_DIR}/${compose}" \
		| sed -n '/^        set -eu$/,/Snapshot written to/p' \
		| sed -e 's/^        //' -e 's/\$\$/$/g' \
			-e "s#^DATADIR=.*#DATADIR=${WORK_DIR}/data#" \
			-e "s#^BACKUP_DIR=.*#BACKUP_DIR=${WORK_DIR}/backup#" \
		> "${WORK_DIR}/snapshot.sh"
	grep -q "Snapshot written to" "${WORK_DIR}/snapshot.sh" || fail "${compose}: snapshot script not found"

	for tar_exit in 1 0; do
		write_broken_tar "${tar_exit}"
		run_snapshot_broken_tar && fail "${compose}: cut-off snapshot (tar exit ${tar_exit}) reported success"
		[ -z "$(snapshots)" ] || fail "${compose}: cut-off snapshot (tar exit ${tar_exit}) kept under its final name"
	done
	pass "${compose}: a cut-off snapshot fails the service"

	# A damaged file left by an older release.
	echo "damaged" > "${WORK_DIR}/backup/preupgrade-10.6.18-MariaDB_-20260101000000.tar.gz"
	run_snapshot || { cat "${WORK_DIR}/log"; fail "${compose}: retry failed"; }
	[ "$(snapshots | wc -l)" -eq 1 ] || fail "${compose}: expected exactly one snapshot after the retry"
	gzip -t "$(snapshots)" || fail "${compose}: snapshot after the retry is damaged"
	mkdir "${WORK_DIR}/restore"
	"${REAL_TAR}" -xzf "$(snapshots)" -C "${WORK_DIR}/restore"
	cmp "${WORK_DIR}/data/table.ibd" "${WORK_DIR}/restore/table.ibd" || fail "${compose}: restored data differs"
	[ "$(find "${WORK_DIR}/backup" -type f | wc -l)" -eq 1 ] || fail "${compose}: leftover files in the backup volume"
	pass "${compose}: the retry replaces it with a snapshot that restores"

	BEFORE="$(snapshots)"
	run_snapshot || fail "${compose}: run with a good snapshot failed"
	grep -q "already exists" "${WORK_DIR}/log" && [ "$(snapshots)" = "${BEFORE}" ] \
		|| fail "${compose}: good snapshot was not kept"
	pass "${compose}: a good snapshot is kept"
done

echo ""
echo "=============================================="
echo "  DB SNAPSHOT RETRY REGRESSION CHECKS PASSED"
echo "=============================================="
