#!/bin/bash
# Build and install Parley on a Mac from a Linux checkout: copy the tree over
# ssh, then run build.sh there. Usage: scripts/remote-build.sh [user@]mac-host
set -euo pipefail
host="${1:?usage: $0 [user@]mac-host}"
root="$(cd "$(dirname "$0")/.." && pwd)"
rsync -a --delete --exclude .build --exclude build --exclude .git "$root/" "$host:parley-build/"
ssh "$host" 'cd ~/parley-build && ./build.sh'
