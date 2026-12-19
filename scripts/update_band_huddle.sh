#!/usr/bin/env bash
set -euo pipefail

git pull --ff-only

# Refresh third-party images to their pinned tags. `docker compose up` alone
# reuses cached images, so an explicit pull is what actually applies bumps.
# Pull checks the registry digest first and skips download when up to date.
echo "Pulling dependency images..."
docker compose pull postgres valkey nginx

# --pull: rebuild against a freshly fetched base image instead of a stale cache
docker build --pull -t band-huddle .

# Ask user if they want to run the db migration
read -r -p "Run db migration before starting? [y/N] " response
if [[ "$response" =~ ^[Yy]$ ]]; then
    echo "Running db migration..."
    docker compose run --rm db-migrate
    echo ""
fi

docker compose up --scale band-huddle=2 -d --no-deps band-huddle

# Ask user if they want to clear container images
read -r -p "Clear container images? [Y/n] " response
if [[ -z "$response" || "$response" =~ ^[Yy]$ ]]; then
    docker image prune --force
fi
