# n8n setup

n8n in queue mode with task runners on Postgres 18 and Redis 8, plus `workflow-pgvector` and `workflow-redis` for use inside workflows.
Run `./generate-env.sh` to create `.env`, then `docker compose up -d`; n8n listens on `127.0.0.1:5678` for a reverse proxy.
To move an old SQLite/KeyDB install onto this stack, see [MIGRATE.md](MIGRATE.md).
