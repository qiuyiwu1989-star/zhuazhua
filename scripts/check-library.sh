#!/bin/bash
# Standalone Swift test runner for Macs with Command Line Tools but no XCTest.
set -euo pipefail
cd "$(dirname "$0")/.."
exec /usr/bin/python3 -I -B scripts/qa/check_library.py
