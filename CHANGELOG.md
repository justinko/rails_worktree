# Changelog

## Unreleased

### Worktree isolation

- Use distinct localhost subdomains for linked worktrees and support named
  service ports. Scope Redis caches, Redis-backed Action Cable channels,
  Active Job queues and `Railtree.namespace` keys by app, checkout and
  environment by default. Subscribe workers using `Railtree.queue_name`.
- Restrict setup to development and test, servers to development and resets to
  linked development. Track checkout ownership without enabling automatic
  deletion. Use `bin/worktree adopt IDENTITY` only after reviewing old data.
- Add `bin/worktree doctor [--json] [--strict]`, optional provisioning and
  shared storage warnings. Both `prepare_primary_clone` and `before_database_drop`
  now receive `(connection, target)`.

### Breaking changes (v1.0 redesign)

- Rename `config/worktree.yml` to `config/railtree.yml` with a strictly validated
  nested schema (`name`, `server`, `isolation`, `setup`, `database`, `database.clone`,
  `database.seeded`). Unknown keys now raise `Railtree::Error`.
- Replace mixed `bin/worktree` flags and colon commands with an `OptionParser`-backed
  subcommand CLI (`up`, `setup`, `server`, `reset`, `prune [--dry-run]`, `archive`,
  `template status|refresh|remove`, `exec`, `info [--json]`, `hook`,
  `version`, `help`). Unknown commands and flags fail loudly with a non-zero exit.
- Replace `Railtree::Server.port` with `Railtree.port` and `Railtree::Setup.marker_path`
  with `Railtree::StateStore#setup_marker_path`. Remove the standalone `railtree:prepare`
  and `railtree:reset` tasks. Use `bin/worktree setup` and `bin/worktree reset`.
- Move all on-disk state under `<common_dir>/railtree/<app>/` and
  `<git_dir>/railtree/<app>/` using a unified versioned `registry.json` (`version: 1`)
  and `checkout.json`. Remove the `clone-v2:` UUID-prefix compatibility hack and legacy
  `railtree-seeded-v1:` PostgreSQL comment parser in favor of structured JSON database comments.
- Auto-discover managed development roles from `config/database.yml` during
  PostgreSQL setup and registration, removing the redundant `databases:` config list.
- Separate `setup.seed` (per-checkout `db:seed`) from `database.seeded.seed_file`
  (reusable template seed file) and add configurable `database.seeded.cache_size`
  and `server.port_range`.
- Rename `config.railtree.mailer` to `config.railtree.mailer_urls` and
  `config.railtree.session_store` to `config.railtree.session_cookie`.
- Shorten the worktree identity slug from 12 to 8 characters (`<slug8>_<hash8>`,
  max 17 bytes) and insert `_<identity>` before trailing `_development`/`_test`
  suffixes on non-conventional database names instead of duplicating the environment name.
- Preserve `Symbol` vs `String` return types in `Railtree.suffixed`.

### Improvements

- Copy checkout-local Active Storage uploads when cloning the PostgreSQL development
  primary. Set `database.clone.copy_uploads: false` to skip the copy. If the source
  file is missing, an existing upload must match the blob's size and checksum.
  Conflicts stop setup before reset drops any databases.
- Extract `Railtree::PostgreSQL::Client` (and cohesive `Railtree::PostgreSQL::*`
  collaborators) using a dedicated isolated `ActiveRecord::ConnectionAdapters::ConnectionHandler`
  for maintenance and verification queries. Cleanup releases idle target connections before
  checking for other clients and switches `ActiveRecord::Base` only for application callbacks.
- Consolidate development worktree setup into a single Rails boot (`railtree:setup` /
  `railtree:pre_setup`) and track newly created empty databases via PostgreSQL OID diffs.
- Detect Git worktrees in pure Ruby by reading `.git` and `commondir` directly,
  avoiding a `git rev-parse` subprocess spawn on every development and test Rails boot.
- Support `dbconsole` in `bin/worktree exec`, `--dry-run` in `bin/worktree prune`, and
  `bin/worktree info [--json]`.
- Add `Railtree.linked?`, `Railtree.namespace(key, separator: "_")`, and
  `Railtree.port(service = nil, root: nil)` (with deterministic secondary service
  ports such as `Railtree.port(:vite)`).
- Check both IPv4 (`127.0.0.1`) and IPv6 (`::1`) loopback availability before
  starting the local server, and decouple the hardcoded Portless patch version.
- Use `bin/worktree exec` to point a single Rails console, dbconsole, or runner
  at another database. Set `database.url_overrides: [primary]` to allow the same
  override with native Rails commands for that role. Thanks to [Janko Marohnić](https://github.com/janko)
  for proposing the use case in [PR #9](https://github.com/justinko/railtree/pull/9).
- Stop setup and list connected sessions by default when a `database.strategy: clone`
  source is in use (`database.clone.on_busy: fail`), instead of silently falling back to
  a slow `pg_dump` and `pg_restore`. Thanks to [Janko Marohnić](https://github.com/janko)
  for proposing the feature in [PR #11](https://github.com/justinko/railtree/pull/11).
- Skip roles confirmed in `database.external` during PostgreSQL worktree cleanup.
  Thanks to [Janko Marohnić](https://github.com/janko) for
  [PR #13](https://github.com/justinko/railtree/pull/13).
- Switch `lc_messages` to `C` for PostgreSQL copy sessions when permitted.
  Thanks to [Janko Marohnić](https://github.com/janko) for
  [PR #12](https://github.com/justinko/railtree/pull/12).
- Ignore PostgreSQL autovacuum workers when checking whether a database is in
  use during cloning, seeded template operations, and worktree cleanup. Thanks to
  [Janko Marohnić](https://github.com/janko) for [PR #10](https://github.com/justinko/railtree/pull/10).
- Read the checkout's port before Rails boots while allowing Rails to load the
  Railtie later in the same process. Thanks to
  [Janko Marohnić](https://github.com/janko) for [PR #8](https://github.com/justinko/railtree/pull/8).

## 0.2.1

- Allow primary cloning with a cleanup callback when the application detaches
  shared resources using `config.railtree.prepare_primary_clone` before setup.
  Unprepared copies remain protected.
- Wait briefly for PostgreSQL to finish disconnecting from a verified
  temporary copy. Stop immediately if the database changes, and refuse
  to publish the copy if connections remain open.

## 0.2.0

- Opt into copying the main checkout's local PostgreSQL development data with
  `--clone` at installation or `clone_databases: [primary]` in `config/worktree.yml`.
  Select additional writers by name. Setup preserves existing worktree databases.
- Request copy-on-write where supported, use ordinary template copies on older
  servers or unsupported filesystems, and stream a dump and restore when the
  source has active connections. Copies retain the source locale and encoding.
- Refuse to publish a copy if Rails would reload the schema over copied rows.
- Protect cloned primary databases from cleanup callbacks that could release
  resources shared with the main checkout. Upgrade all cleanup clients to
  0.2.0 or newer before cloning the primary. Older clients reject the new
  checkout markers and registrations.

## 0.1.1

- Keep Rails application initializers ahead of autoloading. In 0.1.0, configuring
  session isolation could cause Zeitwerk to miss custom acronyms and break boot
  even in test and production.

## 0.1.0

First public release of Railtree for Ruby 3.3+ and Rails 8.

- Run the same Rails app in multiple Git worktrees with isolated databases, session cookies, and local URLs.
- Keep existing development scripts and SQLite paths. Isolate PostgreSQL and MySQL databases automatically.
- Install with `bin/rails generate railtree:install`, then run `bin/worktree` in a linked checkout.
- Opt into Portless, Orca, Codex, Claude Code, and verified cleanup of local PostgreSQL databases.
