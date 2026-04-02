# wp-clone

Clone a client WordPress site into a local Docker environment for update testing. Throw it away when done.

**Production is never written to.** The script reads from the remote server only.

## What it does

1. Pulls `wp-content/` (excluding `uploads/`) from the remote server via FTP or SFTP
2. Creates an `uploads/.htaccess` that proxies image requests to the production URL — no gigabytes of media to download
3. Dumps the remote database (`mysqldump` runs read-only `SELECT` queries)
4. Rewrites production URLs to `http://localhost:<port>` in a local copy of the dump — `dump.sql` is preserved untouched
5. Starts a WordPress + MySQL Docker stack matching the production PHP version
6. Imports the database and runs WP-CLI `search-replace` for serialized data (page builders, widgets, theme options)
7. Prints the local URL

## Dependencies

| Tool | Purpose | Install |
|------|---------|---------|
| Docker + Docker Compose | Local WP stack | https://docs.docker.com/get-docker/ |
| `lftp` | FTP/SFTP filesystem pull | `apt install lftp` / `brew install lftp` |
| `mysqldump` + `mysql` | DB dump and import | `apt install default-mysql-client` / `brew install mysql-client` |

## Setup

```bash
cp client.conf.example client.conf
# Edit client.conf with your client's real values
```

`client.conf` is gitignored — it will never be committed.

## Usage

```bash
# Clone production and start local environment
./clone-wp.sh

# Use a specific config file (e.g. for multiple clients)
./clone-wp.sh --config ~/clients/acme.conf

# Stop containers, remove volumes and local/ when done
./clone-wp.sh --clean
```

## After cloning

Log in at `http://localhost:<LOCAL_PORT>/wp-admin` using your production credentials, then:

1. **Update WordPress core** — Dashboard → Updates
2. **Update plugins** — Plugins → Update Available
3. **Test** — click around, check key pages, forms, and functionality
4. When satisfied, push the updated files and/or DB to production manually

## Testing updates with rollback

Snapshot the baseline before you start updating:

```bash
cd local
git init
git config core.fileMode false
git add -A
git commit -m "baseline"
cd ..
```

> WordPress and plugins write files inside the container as `www-data`, which appears as root on the host. If `git add` gives a "Permission denied" error, run `sudo chmod -R 777 wp-content` first, then retry.

To roll back after a bad update:

```bash
# Stop containers and wipe the DB volume
docker compose -f local/docker-compose.yml down -v

# Restore all files to baseline
cd local
git checkout .
cd ..

# Bring the stack back up and re-import the baseline DB
docker compose -f local/docker-compose.yml up -d
sleep 10  # wait for MySQL to be ready
docker exec -i $(docker compose -f local/docker-compose.yml ps -q db) \
  mysql -h 127.0.0.1 -u root -prootpassword <DB_NAME> < local/dump-local.sql
```

Replace `<DB_NAME>` with the value from your `client.conf`.

> `local/` is a standalone git repo with no relation to the main `wp-clone` repo. The outer `.gitignore` blocks `local/` from being committed here.

Run `--clean --all` when you're done. It wipes `local/` including the snapshot repo.

## Safety

| Concern | How it's handled |
|---------|-----------------|
| Production DB corruption | `mysqldump` sends read-only queries; no DDL/DML reaches production |
| Accidental file upload | `lftp mirror` without `--reverse` can only download |
| Credential exposure | `client.conf` and `local/` are gitignored |
| DB dump leakage | `local/dump.sql` is gitignored |
| URL mix-up | URL rewrite targets `dump-local.sql`; `dump.sql` is untouched |

## File layout

```
wp-clone/
├── clone-wp.sh            # main script (run this)
├── client.conf.example    # config template — copy to client.conf
├── docker-compose.tpl.yml # Docker Compose template
├── .gitignore             # ignores client.conf and local/
└── README.md

local/                     # created at runtime, gitignored
├── wp-content/            # pulled from FTP/SFTP (no uploads/)
│   └── uploads/.htaccess  # proxies missing images to production
├── dump.sql               # raw production DB dump (untouched)
├── dump-local.sql         # URL-rewritten copy for local use
└── docker-compose.yml     # generated from template
```
