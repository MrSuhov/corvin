#!/bin/bash
# Set up the server side of the daily models.json update: the receiver
# (deploy/server/corvin-manifest-put) and the corvin-manifest user it runs as.
#
# The server is shared by four projects. This touches only Corvin's own things:
# /usr/local/sbin/corvin-manifest-put, the corvin-manifest user with its home,
# and the ownership of /var/www/corvin. Safe to run again.
#
#   ./scripts/install-manifest-receiver.sh <public key file>
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REMOTE_HOST="reactor"
PUBKEY_FILE="${1:?usage: $0 <public key file>}"
PUBKEY="$(cat "$PUBKEY_FILE")"
[[ "$PUBKEY" =~ ^ssh-ed25519\ [A-Za-z0-9+/=]+(\ [A-Za-z0-9@._-]+)?$ ]] || { echo "ERROR: not a single ed25519 public key"; exit 1; }

ssh "$REMOTE_HOST" "cat > /usr/local/sbin/corvin-manifest-put.tmp \
    && chmod 755 /usr/local/sbin/corvin-manifest-put.tmp \
    && mv /usr/local/sbin/corvin-manifest-put.tmp /usr/local/sbin/corvin-manifest-put" \
    < "$PROJECT_ROOT/deploy/server/corvin-manifest-put"

ssh "$REMOTE_HOST" "bash -s" <<REMOTE
set -euo pipefail
HOME_DIR=/var/lib/corvin-manifest
# sshd runs a forced command through the login shell, so it cannot be nologin.
id corvin-manifest >/dev/null 2>&1 || useradd --system --home-dir "\$HOME_DIR" --create-home --shell /bin/sh corvin-manifest
# Root owns the key file: the user cannot lift its own restriction.
install -d -m 755 -o root -g root "\$HOME_DIR/.ssh"
echo 'restrict,command="/usr/local/sbin/corvin-manifest-put" $PUBKEY' > "\$HOME_DIR/.ssh/authorized_keys"
chmod 644 "\$HOME_DIR/.ssh/authorized_keys"
chown -R corvin-manifest: /var/www/corvin
REMOTE
echo "Installed."
