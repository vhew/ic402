#!/usr/bin/env bash
# Install the npm that publishes the packages, and check that it is the one that runs.
#
# npm Trusted Publishing (OIDC) needs npm >= 11.5.1, and Node 22 ships npm 10. Pinned, because the
# publish cannot be taken back: npm 12.0.0 shipped a broken provenance publish (it broke the v2.9.0
# run; fixed in 12.0.1). Before a new version here, run scripts/check-npm-pack.sh under it.
# Run by release.yml's npm job, and by release-build.yml's npm-install job (so in every CI run)
# after the same setup steps.
set -euo pipefail

NPM_VERSION=11.21.3

npm install -g "npm@$NPM_VERSION"
hash -r
got="$(npm --version)"
echo "node $(node --version), npm $got ($(command -v npm))"
if [ "$got" != "$NPM_VERSION" ]; then
  echo "::error::npm $NPM_VERSION was installed, but npm $got runs: another one is first on the PATH" >&2
  exit 1
fi
