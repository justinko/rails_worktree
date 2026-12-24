# Changelog

## Unreleased

- Use `bin/worktree with-database-urls` to point a single Rails console or
  runner at another database. Thanks to [Janko Marohnić](https://github.com/janko)
  for proposing the use case in [PR #9](https://github.com/justinko/railtree/pull/9).
- Stop setup and list connected sessions by default when a `database_strategy: clone`
  source is in use (`clone_on_busy: fail`), instead of silently falling back to
  a slow `pg_dump` and `pg_restore`. Set `clone_on_busy: dump` to opt into live
  dumps (which now also report the connected session names). Wait briefly for
  Railtree's own verification connection to disconnect from the source before
  treating it as busy. Thanks to [Janko Marohnić](https://github.com/janko) for
  proposing the feature in [PR #11](https://github.com/justinko/railtree/pull/11).
- Skip roles confirmed in `external_databases` during PostgreSQL worktree
  cleanup so apps with external roles or a shared-primary cache role can enable
  pruning. Thanks to [Janko Marohnić](https://github.com/janko) for
  [PR #13](https://github.com/justinko/railtree/pull/13).
- Switch `lc_messages` to `C` for PostgreSQL copy sessions when permitted so
  copy-on-write cloning works on servers with localized default diagnostics.
  Thanks to [Janko Marohnić](https://github.com/janko) for
  [PR #12](https://github.com/justinko/railtree/pull/12).
- Ignore PostgreSQL autovacuum workers when checking whether a database is in
  use during cloning, seeded template operations, and worktree cleanup. Thanks to
  [Janko Marohnić](https://github.com/janko) for [PR #10](https://github.com/justinko/railtree/pull/10).
- Read the checkout's port with `Railtree::Server.port` before Rails boots.
  Requiring `railtree/server` or `railtree/setup` early now lets Rails load
  the Railtie later in the same process. Thanks to
  [Janko Marohnić](https://github.com/janko) for [PR #8](https://github.com/justinko/railtree/pull/8).
- Choose fresh setup, a main checkout clone or a reusable seeded PostgreSQL
  template with `database_strategy`. Override it per setup with
  `--database-strategy`. Resets rebuild using the selected strategy.
- Replace `clone_databases` with `database_strategy: clone` and `clone_roles`.
  Use `--database-strategy=clone` in place of the installer’s `--clone`.
- Reuse up to three seeded PostgreSQL templates across branches per repository,
  app name and cluster. A fourth fingerprint replaces the least recently used
  template. Allow room for a temporary replacement and each checkout copy.
  `template:status` shows cache usage, `template:refresh` rebuilds the current
  fingerprint and `template:remove` clears all verified templates.
- Set `config.railtree.seeded_template_safe_to_copy = true` to allow cleanup
  without a preparation hook when reusable seeds have no shared resource
  references. Main database clones still require the hook for cleanup callbacks.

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
