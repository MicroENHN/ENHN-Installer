"""First-run database bootstrap — single-process replacement for the old
PS child-process chain (createdb + alembic + bootstrap_admin).

Runs entirely in-process to avoid PowerShell 5.1 Start-Process quirks:
  1. ensure the application database exists (CREATE DATABASE via the
     'postgres' maintenance db — asyncpg, no external binaries)
  2. --migrate   → alembic upgrade head (in-process alembic API)
  3. --bootstrap → facility + branch + admin role/user
     (reuses scripts/bootstrap_admin.py logic)

Usage (cwd must be backend/ so .env is picked up):
    python scripts/db_init.py --create-only
    python scripts/db_init.py --migrate --bootstrap \
        --username admin --password <pw> --facility "ENHN"
Exit code is 0 on success; non-zero on failure (details on stderr).
"""
import argparse
import asyncio
import os
import sys
from pathlib import Path
from urllib.parse import unquote, urlparse

BACKEND = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BACKEND))
os.chdir(BACKEND)


def _db_url() -> str:
    from app.core.config import settings
    return settings.database_url.replace("+asyncpg", "")


async def ensure_database() -> None:
    import asyncpg
    u = urlparse(_db_url())
    admin_dsn = (
        f"postgresql://{unquote(u.username or '')}:{unquote(u.password or '')}"
        f"@{u.hostname}:{u.port or 5432}/postgres"
    )
    dbname = (u.path or "/").lstrip("/") or "enh"
    conn = await asyncpg.connect(admin_dsn, timeout=30)
    try:
        exists = await conn.fetchval(
            "SELECT 1 FROM pg_database WHERE datname = $1", dbname)
        if not exists:
            await conn.execute(f'CREATE DATABASE "{dbname}"')
            print(f"[db-init] database '{dbname}' created")
        else:
            print(f"[db-init] database '{dbname}' already exists")
    finally:
        await conn.close()


def migrate() -> None:
    from alembic import command
    from alembic.config import Config
    cfg = Config(str(BACKEND / "alembic.ini"))
    cfg.set_main_option("script_location", str(BACKEND / "alembic"))
    command.upgrade(cfg, "head")
    print("[db-init] alembic upgrade head done")


async def bootstrap(username: str, password: str, facility: str) -> None:
    sys.path.insert(0, str(BACKEND / "scripts"))
    import bootstrap_admin as ba
    sys.argv = [
        "bootstrap_admin.py",
        "--username", username,
        "--password", password,
        "--facility", facility,
    ]
    await ba.main()
    print("[db-init] admin bootstrap done")


async def amain() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--create-only", action="store_true",
                    help="only ensure the database exists")
    ap.add_argument("--migrate", action="store_true")
    ap.add_argument("--bootstrap", action="store_true")
    ap.add_argument("--username", default="admin")
    ap.add_argument("--password", default="")
    ap.add_argument("--facility", default="ENHN Facility")
    ap.add_argument("--log", default="",
                    help="append all output to this file (avoids PS pipe issues)")
    a = ap.parse_args()

    if a.log:
        _lf = open(a.log, "a", encoding="utf-8")
        sys.stdout = _lf
        sys.stderr = _lf

    try:
        await ensure_database()
    except Exception as e:  # noqa: BLE001
        print(f"[db-init] ensure_database failed: {e}", file=sys.stderr)
        # non-fatal when --migrate isn't requested? No — DB must exist.
        return 2

    if a.create_only or not (a.migrate or a.bootstrap):
        return 0
    try:
        if a.migrate:
            # alembic env.py calls asyncio.run() internally — must run on a
            # thread with no running event loop.
            await asyncio.to_thread(migrate)
        if a.bootstrap:
            await bootstrap(a.username, a.password or "", a.facility)
    except Exception as e:  # noqa: BLE001
        print(f"[db-init] failed: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(asyncio.run(amain()))
