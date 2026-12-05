#!/bin/bash
set -e

echo "=========================================================="
echo "🚀 Deploying Scampolo Stack (Haskell + Sidecar + Bot)"
echo "=========================================================="

# 1. Ensure .env file exists
if [ ! -f .env ]; then
    echo "✖ Error: .env file not found in current directory!"
    exit 1
fi

# 2. Build / Pull latest containers
echo "📦 Building and pulling services..."
docker compose build
docker compose pull db migrator

# 3. Start PostgreSQL Database
echo "🐘 Starting PostgreSQL Database (scampolo-db)..."
docker compose up -d db

# 4. Wait for Database to pass healthcheck
echo -n "⏳ Waiting for Database to be healthy"
until [ "$(docker inspect -f '{{.State.Health.Status}}' scampolo-db 2>/dev/null)" == "healthy" ]; do
    echo -n "."
    sleep 1
done
echo -e "\n✔ Database is healthy!"

# 5. Run Database Migrations via Sqitch
echo "🔄 Running Database Migrations via Sqitch..."
docker compose run --rm migrator

# 6. Start Playwright Sidecar
echo "🎭 Starting Avito Sidecar (Playwright)..."
docker compose up -d avito-sidecar

# 7. Wait for Sidecar to initialize Chrome & Proxy
echo -n "⏳ Waiting for Sidecar to initialize browser"
until [ "$(docker inspect -f '{{.State.Health.Status}}' scampolo-avito-sidecar 2>/dev/null)" == "healthy" ]; do
    echo -n "."
    sleep 2
done
echo -e "\n✔ Sidecar is healthy and accepting connections on port 8081!"

# 8. Start Haskell Backend & Customer Telegram Bot
echo "🧠 Starting Haskell Server (scampolo-server) & Telegram Bot..."
docker compose up -d scampolo-server scampolo-bot

# 9. Clean up dangling builder images to save disk space
echo "🧹 Cleaning up dangling images..."
docker image prune -f

echo "=========================================================="
echo "🎉 Scampolo Stack Deployed Successfully!"
echo "=========================================================="

# 10. Show live status of all services
docker compose ps