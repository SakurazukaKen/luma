#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")"
python3 -B Review/launch.py "$@"
