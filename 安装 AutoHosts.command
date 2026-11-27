#!/bin/bash
set -e
cd "$(dirname "$0")"
./Scripts/install-local.sh
open /Applications/AutoHosts.app
