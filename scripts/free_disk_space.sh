#!/usr/bin/env bash
set -euo pipefail

# Free disk space on GitHub Actions runners before pulling/saving large Docker images.
# Guarded so it never deletes system directories on developer workstations unless --force is given.

force=false
if [[ "${1-}" == "--force" ]]; then
  force=true
fi

if [[ "${GITHUB_ACTIONS-false}" != "true" && "$force" != "true" ]]; then
  printf 'Skipping system directory cleanup (GITHUB_ACTIONS != true; pass --force to override).\n'
  exit 0
fi

printf '=== Disk space before cleanup ===\n'
df -h /

runner_paths=(
  /usr/share/dotnet
  /usr/local/lib/android
  /opt/ghc
  /opt/hostedtoolcache/CodeQL
  /usr/local/.ghcup
  /usr/share/swift
  /usr/local/share/boost
)

for dir in "${runner_paths[@]}"; do
  if [[ -d "$dir" ]]; then
    printf 'Removing %s ...\n' "$dir"
    sudo rm -rf "$dir" || true
  fi
done

if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  printf 'Pruning unused Docker images, containers, build cache, and volumes...\n'
  docker system prune -af || true
  docker volume prune -f || true
fi

printf '=== Disk space after cleanup ===\n'
df -h /
