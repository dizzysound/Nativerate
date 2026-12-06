#!/bin/bash
# DEPRECATED (security): This script previously installed MediaRemoteAdapter_MediaRemoteAdapter.bundle
# (containing run.pl, executed by /usr/bin/perl at app launch) into world-writable /Users/Shared,
# allowing local code execution by other users on multi-user Macs.
# Use scripts/typecheck/make_xcode_dev_app.sh instead, which embeds MediaRemoteAdapter safely inside
# the signed .app bundle without touching /Users/Shared.
set -euo pipefail
cat >&2 <<'MSG'
error: scripts/typecheck/make_portable_dev_app.sh is deprecated and disabled.
Executing MediaRemoteAdapter's run.pl from world-writable /Users/Shared is unsafe on multi-user Macs.
Use ./scripts/typecheck/make_xcode_dev_app.sh instead (it embeds MediaRemoteAdapter inside the signed .app).
MSG
exit 1
