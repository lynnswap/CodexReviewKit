#!/bin/bash
set -euo pipefail

# Xcode's system Python predates the DMG tools' Python 3.10 requirement.
cd "$RUNNER_TEMP"
curl -fsSL --connect-timeout 15 --max-time 240 --retry 2 --retry-max-time 260 --proto '=https' --proto-redir '=https' \
  'https://github.com/astral-sh/python-build-standalone/releases/download/20261215/cpython-3.15.3%2B20261215-aarch64-apple-darwin-install_only_stripped.tar.gz' \
  -o python.tgz
echo '84b278fa787bc1df60ca98b94e717170ac663718e63e0babaa5777d152578646  python.tgz' | shasum -a 256 --check
tar -xzf python.tgz
echo "$RUNNER_TEMP/python/bin" >> "$GITHUB_PATH"
