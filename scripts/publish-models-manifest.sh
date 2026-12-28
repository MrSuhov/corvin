#!/bin/bash
# Regenerate models.json and publish it to hyperstack.ru.
#
# Runs daily in GitHub Actions (.github/workflows/models-manifest.yml), which
# picks up model files replaced upstream. Run it by hand after changing
# ModelCatalog.json or models-pins.json to not wait for that. Clients pick the
# new catalogue up without an app release.
#
#   ./scripts/publish-models-manifest.sh            # generate, upload, verify
#   ./scripts/publish-models-manifest.sh --dry-run  # generate only
#
# Exit code 3: published, but a model's new upstream version was held back
# because its format changed. See generate-models-manifest.py.
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOCAL="$PROJECT_ROOT/build/models.json"
PUBLIC_URL="https://hyperstack.ru/corvin/models.json"
# The receiver checks the manifest before it replaces the published one. In CI
# the destination is a key that can run nothing else.
SSH_DESTINATION="${CORVIN_MANIFEST_SSH:-reactor}"

DRY_RUN=false
[ "${1:-}" = "--dry-run" ] && DRY_RUN=true

echo "=== Generating manifest ==="
HELD=0
"$PROJECT_ROOT/scripts/generate-models-manifest.py" --out "$LOCAL" || HELD=$?
[ "$HELD" = 0 ] || [ "$HELD" = 3 ] || exit "$HELD"

if curl -fsS "$PUBLIC_URL" | python3 -c '
import json, sys
new, old = json.load(open(sys.argv[1])), json.load(sys.stdin)
new.pop("generatedAt"), old.pop("generatedAt", None)
sys.exit(new != old)' "$LOCAL"; then
    echo "=== Nothing changed, not uploading ==="
    exit "$HELD"
fi

if [ "$DRY_RUN" = true ]; then
    echo "=== Dry run: there are changes, not uploading ==="
    exit "$HELD"
fi

echo "=== Uploading ==="
ssh "$SSH_DESTINATION" /usr/local/sbin/corvin-manifest-put < "$LOCAL"

echo "=== Verifying published copy ==="
REMOTE_SHA=$(curl -fsS "$PUBLIC_URL" | shasum -a 256 | cut -d' ' -f1)
LOCAL_SHA=$(shasum -a 256 < "$LOCAL" | cut -d' ' -f1)
if [ "$REMOTE_SHA" != "$LOCAL_SHA" ]; then
    echo "ERROR: served manifest does not match the file just uploaded"
    echo "  local:  $LOCAL_SHA"
    echo "  remote: $REMOTE_SHA"
    exit 1
fi
echo "  $PUBLIC_URL matches the local manifest"
echo "=== Done ==="
exit "$HELD"
