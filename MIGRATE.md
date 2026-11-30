# Migration

Moves an old single-host install onto this stack: `n8n` on SQLite, and optionally `vectordb` (pgvector, Postgres 16) and `keydb`. Take a VM backup first, then run as root:

```sh
bash <(curl -fsSL https://raw.githubusercontent.com/nicolaeser/n8n-setup/main/migrate-legacy.sh) /opt/n8n
```

The script keeps the encryption key and all passwords, and compares workflows, pgvector rows and Redis keys. If a step fails, it restores the old stack. On success it **deletes the migrated old data** and runs the new stack from `/opt/n8n`.

If the old stack has no `vectordb` or `keydb`, that part is skipped and the new `workflow-*` service starts empty. To skip a service that exists, pass `--no-vectordb` or `--no-keydb`; its data is left untouched.

Afterwards, change the host in n8n credentials from `vectordb` to `workflow-pgvector` and from `keydb` to `workflow-redis`.

More options: `--with-executions` also moves the execution history, and `--yes` skips the confirmation. If the old services have different names, set `OLD_N8N_SERVICE`, `OLD_VECTOR_SERVICE` or `OLD_KEYDB_SERVICE`.
