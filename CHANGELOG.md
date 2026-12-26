# Changelog

## Unreleased

- Set `server.service_name` with `server.portless: true` to choose a development
  hostname independently of the app's `name`. Linked worktrees keep their
  checkout prefix. Database names, queue prefixes and session cookie keys
  stay the same.

## 1.1.0

- Set `database.server_url_overrides: [primary]` to let a linked development
  server use a database URL with `bin/rails server` or a launcher that boots
  Rails from `config.ru`. Existing `database.url_overrides` settings still apply
  only to console, runner, and dbconsole. Thanks to [Janko Marohnić](https://github.com/janko)
  for [suggesting server support](https://github.com/justinko/railtree/pull/28#issuecomment-8077563168).
- Pass arguments to the server with `bin/worktree server -- --binding 127.0.0.1`.
  Railtree reserves environment and port options so the server stays in development
  and uses the port assigned by Railtree or Portless.

## 1.0.0

Railtree 1.0 is the first stable release. Run the same Rails app in several Git
worktrees, sign in as different users in the same browser, and run jobs and
tests without sharing a development database. The [documented public API](https://github.com/justinko/railtree/blob/v1.0.0/README.md#versioning)
now follows Semantic Versioning.

### Breaking changes for 0.x users

**Before booting a linked checkout**, replace the old `bin/worktree` and move
your settings to the [nested configuration in `config/railtree.yml`](https://github.com/justinko/railtree/blob/v1.0.0/README.md#configuration).
The installer preserves existing files. Railtree ignores `config/worktree.yml`,
so a checkout with only the old file can connect to the main databases.

- Update launchers and agent hooks to use the `setup`, `server`, `reset` and
  `hook` subcommands in place of `--skip-server`, `--server`, `--reset` and
  `--agent-hook`. Use `Railtree.port` to read the port before Rails boots.
- Review existing databases before reuse or cleanup. The checkout slug now
  uses up to eight characters, custom database names can change, and Railtree
  stores checkout and registry data in new locations. Setup discovers managed
  PostgreSQL roles from `database.yml` automatically.
- Rename `config.railtree.mailer` to `config.railtree.mailer_urls` and
  `config.railtree.session_store` to `config.railtree.session_cookie`.
  Both `prepare_primary_clone` and `before_database_drop` now take
  `(connection, target)`. `Railtree.suffixed` preserves symbols and strings.
- Drain or move pending jobs before switching queue names. Configure workers
  to subscribe to the queues returned by `Railtree.queue_name`.

### Worktree isolation

- Open each linked worktree on a distinct localhost subdomain. Use
  `server.services` to assign ports to additional processes such as Vite.
- Keep Redis cache entries, Redis-backed Action Cable channels and Active Job
  queues separate by app, checkout and environment, including on main in
  development and test. Use `Railtree.namespace` for your own keys.
- Run `bin/worktree doctor` to check database and service settings, or
  `bin/worktree info` to inspect a checkout without booting Rails. Both support
  `--json`. Add `--strict` to make diagnostics fail on warnings.
- Track checkout ownership even when pruning is off. Preview cleanup with
  `bin/worktree prune --dry-run`. Use `bin/worktree adopt IDENTITY` to reuse
  previously recorded data after reviewing it.

### Setup and PostgreSQL

- Choose fresh setup, a development clone or a reusable seeded template with
  `database.strategy`. Railtree caches up to three seeded templates by default
  and reuses them across branches when the inputs match.
- Use `setup.seed` to run seeds per checkout and `setup.provision` with
  `config.railtree.after_setup` to provision external resources for that checkout.
- Copy referenced local Active Storage uploads when cloning the development
  primary. Set `database.clone.copy_uploads: false` to skip the copy. Conflicting
  files stop a reset before Railtree drops the existing databases.

### Community contributions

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
