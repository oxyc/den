#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

run() {
  local started=$SECONDS
  echo "==> $*"
  "$@"
  echo "<== $* ($((SECONDS - started))s)"
}

run dash deploy/atlas-dataset-sync.test.sh
run dash deploy/den-cloudflare-purge.test.sh
run dash deploy/den-update.test.sh
run dash deploy/edge-provider-cache.test.sh
run bash deploy/hearth-controller-deploy.test.sh
run bash deploy/render-env.test.sh
run dash deploy/restic-maintenance.test.sh
run bash deploy/unit-stamp.test.sh

for suite in deploy/den-embed-proof.test.py deploy/public_caddy_test.py deploy/public_host_updater_test.py \
  deploy/public_listener_test.py deploy/public_reel_rollout_test.py deploy/watchdog_test.py; do
  run env PYTHONDONTWRITEBYTECODE=1 python3 "$suite"
done

(
  cd spec/tools
  run env PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -p 'test_*.py'
)
