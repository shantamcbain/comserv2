#!/bin/bash
# Twiggy startup was removed: its event loop stops accepting and spins at
# 100% CPU. This starts the Catalyst dev server on the given port.
cd "$(dirname "$0")/.."

PORT="${1:-3001}"

exec perl script/comserv_server.pl -p "$PORT" -r
