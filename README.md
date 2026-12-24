# Railtree

[![Gem Version](https://badge.fury.io/rb/railtree.svg)](https://rubygems.org/gems/railtree)
[![CI](https://github.com/justinko/railtree/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/justinko/railtree/actions/workflows/ci.yml)

Run multiple copies of your Rails app side by side, each with its own databases, cookies, and URL.

Railtree uses the Git checkout path to identify a worktree. Switching branches keeps the same
database and port. The main checkout keeps its existing database names. Production never inspects Git.

## Quick start

Railtree requires Ruby 3.3+, Rails 8.0+, and Git. Add it to your Gemfile outside any environment group.

```ruby
gem "railtree"
```

```sh
bundle install
bin/rails generate railtree:install
```

The installer adds `config/worktree.yml` and an executable `bin/worktree`. It leaves existing
files in place, including `bin/dev`, `bin/setup`, and `config/database.yml`. Commit the Gemfile,
lockfile, and generated files so they're available in new worktrees.

```sh
git worktree add -b feature ../myapp-feature
cd ../myapp-feature
bin/worktree
```

Railtree prepares the checkout, prints its URL, and starts your existing `bin/dev` or falls back
to `bin/rails server`. The default uses localhost and a stable port between 10000 and 29999 for
each linked app. The main checkout defaults to 3000. Override a collision with
`PORT=4100 bin/worktree`. Your launcher needs to honor `PORT`. Run `bin/worktree --server`
to start again without setup.

For a monorepo, install and run Railtree in each Rails app directory. Use a distinct
`--app-name` per app. Linked files come from the same subdirectory in the main checkout.

### Read the port before Rails boots

If you run a Ruby launcher such as `bin/dev` directly and it boots Rails in the
same process, read the checkout's port before loading the application.

```ruby
require "bundler/setup"
require "railtree/server"

ENV["PORT"] = Railtree::Server.port.to_s
```

Run this from the Rails app directory or pass its path to `Railtree::Server.port`.
It returns the same integer port as the local launcher and honors an explicit
`PORT`. Your server still needs to bind the port. The helper neither reserves
it nor starts Portless. For a proxy URL, use `bin/worktree --server` and let
your launcher use the port assigned by Portless.

Use `require "railtree/server"` or `require "railtree/setup"` before boot.
Leave `require "railtree"` to Rails' normal `Bundler.require` so Railtree
can register its database, session and URL hooks.

## Database isolation

Linked worktrees apply these rules in development and test during Rails boot and database tasks.
No edits to a standard Rails database configuration are required.

| Configuration | Behavior |
| --- | --- |
| SQLite | Keeps local paths such as `storage/development.sqlite3` and in-memory databases. Rejects files outside this checkout. |
| PostgreSQL, MySQL (mysql2 or Trilogy) | Adds the worktree identity to each database name. For example, `myapp_development` becomes `myapp_feature_a1b2c3d4_development`. |
| Multiple databases | Replicas naming the same database follow their writer. Boot stops if different source names map to one worktree database. |
| External database | To share an unmanaged connection, set `database_tasks: false` on it and list its role under `external_databases`. The app can still write to it. |
| No Active Record | The generator sets `database: false` and Railtree skips its database tasks. |

Specify an adapter and database in each development and test configuration. Connection URLs
can supply credentials and hosts. A URL that changes the target name or adapter stops boot.
URL-only configurations need explicit database settings. If you handle isolation yourself,
set `database: false`. This skips implicit `bin/setup` and database tasks and rejects
`--reset`. Use `setup_command` for any preparation your app still needs.

Railtree reserves seven bytes for parallel test worker suffixes such as `_999999`.
The isolated test name can use up to 56 bytes on PostgreSQL and 57 on MySQL.
Development names retain the full 63 and 64 bytes respectively.

`Railtree.database("development")` and `Railtree.database("development", "queue")`
return conventional database names. Use the actual Active Record connection
configuration to inspect custom database names. PostgreSQL cleanup has stricter requirements below.

### Use another database for one command

To inspect a scratch database from a linked worktree, supply the URL inline
and start a Rails console without running setup.

```sh
DATABASE_URL=postgresql://localhost/scratch \
  bin/worktree with-database-urls console
```

To query a reporting replica, use an account with read-only permissions.

```sh
PRIMARY_DATABASE_URL=postgresql://reader@replica.example.test/reporting \
  bin/worktree with-database-urls runner 'puts Order.count'
```

The command selects `primary` by default. As in Rails, `PRIMARY_DATABASE_URL`
takes precedence over `DATABASE_URL`. Check for an exported primary URL before
using the fallback. Supply each named role's URL and select it explicitly.

```sh
QUEUE_DATABASE_URL=postgresql://localhost/scratch_jobs \
  bin/worktree with-database-urls --roles=queue console

DATABASE_URL=postgresql://localhost/scratch \
QUEUE_DATABASE_URL=postgresql://localhost/scratch_jobs \
  bin/worktree with-database-urls --roles=primary,queue runner 'puts Order.count'
```

Only `console` and `runner` support overrides, in development or test
(`runner -e test`). Each selected role must already have an adapter and database
in the active environment in `config/database.yml`. Use the same PostgreSQL,
mysql2 or Trilogy adapter and omit an explicit `url:` on that role. PostgreSQL
database names must fit in 63 bytes after URL decoding. For Trilogy, a host in
the override URL replaces the socket inherited from `database.yml`. Replica
and external database protections still apply. Other roles keep their usual
targets, including any separate reader for the original writer.

Railtree removes the selected URL variables from the command's environment
before loading Rails. A fresh command uses normal isolation again. Keep URLs
inline since an exported URL can still conflict on the next boot. If you only
need a host or credentials, omit the database name and use ordinary Rails
commands, for example `DATABASE_URL=postgresql://localhost bin/rails console`.
The host determines which server you contact. Verify it before running tasks.

Railtree excludes selected roles from database tasks and blocks Rails task
loading and worktree database management during the command. Run migrations,
seeds, tests, setup, resets, copying, template maintenance and cleanup separately.
For linked setup and for archive or prune, remove database names and task or
replica settings from environment URLs before starting.

**Application code can still write.** Initializers, console input, runner scripts
and direct database calls have the account's permissions. Selecting a replica
doesn't enforce read-only access. The command doesn't register the target for
cleanup or change existing registrations. Choosing a database that already
belongs to a worktree leaves that worktree's cleanup rules in effect.

## Choosing a database strategy

Choose the starting records first. A worktree gets its own database either way.
Changes in that database stay local, but the rows can still refer to files, jobs,
or accounts outside it.

| What do you need in a new worktree? | Start with | What to check |
| --- | --- | --- |
| A clean slate or today's sample records | Fresh setup | Keep the default. Let Rails prepare the schema and run the app's seeds. |
| The cart and discount combination that triggered a bug locally | Development clone | Copy only the PostgreSQL writers you need. Check that copied records are safe to use. |
| A large schema or slow seeds, without your own edits | Seeded template | Use local PostgreSQL and reusable seed records. Measure the first build and later copies separately. |
| Several agents creating sample accounts in another service | Fresh setup | Give each checkout a unique external namespace and make provisioning safe to retry. |

### Start fresh

Leave the strategy unconfigured, or set this in `config/worktree.yml`.

```yaml
database_strategy: fresh
```

A new worktree follows your usual setup. With standard Rails preparation,
Rails runs seeds when it initializes a database with seeding enabled.
An existing database keeps its records. Set `seed: true` to run an explicit
seed pass on each normal setup. Make the seeds safe to repeat, since a fresh
setup may already have run them.

### Start from a local example

For example, you have a cart with two coupons in the main checkout and want
to try two fixes on separate branches. [Clone the development primary](#clone-development-data-from-postgresql)
into each new worktree. Each copy starts with those coupons and diverges
independently. Later changes to the main database do not sync into either copy.

A copied invoice can still contain the same payment reference. A database copy
does not duplicate the payment account or authorize another refund. Prefer fresh
setup if creating or deleting copied records could act on someone else's resources.
Keep job queues and caches out of the copy.

### Reuse clean seeds

Choose `seeded` when a large schema or a slow catalog import dominates setup
and every checkout can start with the same sample data. On first install use
`bin/rails generate railtree:install --database-strategy=seeded`. Otherwise,
edit `config/worktree.yml`.

```yaml
database_strategy: seeded
seed_dependencies: [lib/catalog, data/books.csv] # Optional files or directories
template_max_age: 7d                            # Optional, no expiry by default
```

The first linked checkout builds a temporary PostgreSQL database from the
development primary's Ruby schema dump, applies outstanding migrations, runs
`db/seeds.rb`, and disables connections to the finished template. It then copies
that template to the checkout. A warm setup skips the build, even if the main
app is running. The main database can be absent. Each copy has independent
rows and sequences. Other writers and tests follow normal Rails setup.

Use the same local PostgreSQL permissions and conventional names as for
[development clones](#clone-development-data-from-postgresql). Keep seeds
deterministic and confined to the primary. Seed code can still write to other
connections, start jobs, or call external services. Do that work separately.
To provision each checkout, set `seed: true` and put **only reusable records**
in `db/railtree_seeds.rb`. Railtree uses that file to build the template and
runs the ordinary `db:seed` on each checkout setup. Make that step idempotent.

If you use `before_database_drop`, check whether the reusable records refer
to any shared resources. For example, a book catalog with titles and authors
can be copied safely if cleanup only removes cover images uploaded after
setup. In that case you can declare the template safe to copy without a
preparation hook.

```ruby
# config/environments/development.rb
config.railtree.seeded_template_safe_to_copy = true
```

This is an explicit promise by the app. Railtree cannot inspect what your
cleanup code deletes. If the template includes shared storage keys or other
external references, use [`prepare_primary_clone`](#clone-development-data-from-postgresql)
to detach them. A configured hook always runs and its failure stops setup.
The declaration never applies to a copy of the main database.

Railtree keeps **up to three seeded templates** per repository, application
name and PostgreSQL cluster. Worktrees on any branch share a template when
their inputs have the same fingerprint. For example, if a branch adds a
migration, its first new checkout builds a second template. A new checkout
of the original branch can still reuse the first one. When the cache is
full, a new fingerprint replaces the least recently used template.

The fingerprint covers the schema, migrations, `db/seeds.rb`, files under
`db/seeds/`, the split seed file, `Gemfile.lock`, declared dependencies,
Rails and PostgreSQL versions, and database settings. List app-relative
paths in `seed_dependencies` for other helpers and data. Refresh manually
for environment changes. Set `template_max_age` to a positive duration
(`30s`, `15m`, `12h`, `7d`) to limit reuse. Age runs from the original
build, even after repeated copies. An expired match is rebuilt in place.
Choose fresh for data that must be current.

Railtree passes the primary's template, encoding, locale, collation, character
type, tablespace and connection limit settings to Rails when building the
template. Changing these settings changes the fingerprint. If you set `template`
in `database.yml`, choose a designated PostgreSQL template such as `template0`.
Check that any custom template contains only reusable data. Railtree must own
the staging database to verify and remove it.

Run these in a linked checkout with the seeded strategy enabled.

```sh
bin/worktree template:status   # current fingerprint's state and cache occupancy
bin/worktree template:refresh  # rebuild just this fingerprint, even when current
bin/worktree template:remove   # remove all verified templates and their files
```

Status reports `missing` for an empty cache, `stale` if only other
fingerprints are cached, or `current` or `expired` for a match. Checking
status leaves the eviction order unchanged. Refresh follows the same
eviction rules as setup. Removal skips any database Railtree cannot verify
and reports an error. Clear the cache before deleting the repository.

Builds and copies run one at a time. A failed build leaves all cached
templates intact. Archive and prune leave the cache alone. Template
maintenance and eviction leave checkout databases alone. Allow space for
three templates, a temporary replacement, any associated files, and a full
copy per checkout. After a forced kill, review any orphaned `railtree_stage_`
or `railtree_previous_` databases manually.

### Override one checkout

```sh
bin/worktree --database-strategy=clone --skip-server
bin/worktree --database-strategy=fresh --skip-server
```

An override applies to this invocation in a linked development checkout.
Changing strategies uses that strategy's default options. Ordinary setup
keeps existing databases. Add `--reset` only to discard the checkout's data
and rebuild using the selected strategy. Railtree checks the copy strategy's
prerequisites before running cleanup callbacks or dropping databases. A reset
is still destructive. A later failure during copying, migration or seeding
can leave the checkout incomplete. Resetting a copy requires conventional
local PostgreSQL names and one test primary.

### Compare setup time

From a Railtree source checkout, `SAMPLES=3 TABLES=50 RECORDS=500 bundle exec ruby script/compare-templates`
times a fictional catalog on a disposable server. The first seeded sample
includes the build. Use your own checkout timings to choose a strategy.

Use a disposable local project with synthetic data. Measure the same revision
with the same dependencies and services. In each **new linked checkout**, set
the strategy before any setup hook runs, then time setup without server startup.

```sh
time bin/worktree --skip-server
```

1. Compare several fresh checkouts per strategy, alternating the order. Use the
   median wall time. Timing a rerun in the same checkout skips initial creation.
2. Check the setup output for the copy method. Try both an idle source and a
   running app. Include any time needed to restore files or create external resources.
3. Time schema loading and seeding separately in a disposable test harness if
   setup is slow. Rails boot, asset builds, or test database preparation may
   dominate. Count only runs where the same workflow works afterward.
4. For a one-time preparation cost, divide that cost by the seconds saved per
   checkout and round up. For example, 30 seconds up front and 6 seconds saved
   per checkout break even after 5 checkouts. There is no payback if setup gets slower.

Switching branches keeps the checkout's database. Run normal setup for pending
migrations. Changing the strategy affects missing databases only. Use
`bin/worktree --reset` only to discard local changes and rebuild from scratch.
With [PostgreSQL cleanup](#postgresql-cleanup) enabled, archive or prune the
registered checkout databases when finished. External resources need their own
cleanup policy.

### Integrate with an existing setup command

If your app already owns database naming and cleanup, call the seeded
builder directly from a development task after Rails loads the configuration.
Keep your primary pool established. Validate the checkout suffix independently
and pass the expected isolated name.

```ruby
require "railtree/seeded_template"

primary = ActiveRecord::Base.configurations.configs_for(env_name: "development", name: "primary")
Railtree::SeededTemplate.prepare!(
  primary: primary,
  destination: "library_#{Railtree.identity}_development",
  name: "library",
  seed_dependencies: ["data/books.csv"]
)
```

The caller owns the checkout lock, registration, secondary databases and
cleanup. Existing destinations are preserved. The same three-template
cache applies, and each generation keeps its own files until replacement
or removal. To include local files, pass
`artifacts:` with an object implementing `capture(connection, directory)` and
`restore(connection, directory)`. Capture copies reusable files into an empty
directory under Git's common directory. Restore gets that generation's
directory and the temporary copy's connection. Verify files before use, copy
them independently, and raise or return false to stop publication. Keep restore
safe to retry. Railtree cannot undo application filesystem writes. Never put
secrets or user uploads in the shared cache.

## Clone development data from PostgreSQL

The installer suggests cloning when it detects a compatible local PostgreSQL
configuration. It checks the app's settings without connecting to the database.
To start new worktrees with the data in your main checkout, run
`bin/rails generate railtree:install --database-strategy=clone` on first install. For an existing
installation, add this setting to `config/worktree.yml`.

```yaml
database_strategy: clone
```

The default is the primary only. To copy additional writers, set
`clone_roles: [primary, analytics]`. When upgrading, replace the old
`clone_databases` setting with `database_strategy: clone` and move its list
to `clone_roles`. Remove an empty list to keep fresh setup.
Cloning is off by default. Leave queue and cache databases off the list to avoid
replaying jobs or copying stale entries. Copied rows can still point to shared
external resources. Railtree leaves uploaded files and Redis data alone.

In a linked checkout, `bin/worktree` and agent setup hooks copy each missing
destination before normal setup runs the branch's migrations. For example,
`myapp_development` becomes `myapp_feature_a1b2c3d4_development`. If the source
doesn't exist, Rails prepares that role normally. Rerunning setup keeps existing
databases. Test databases are prepared separately. `--reset` rebuilds from the
selected source. An explicit `seed: true` still runs seeds after setup.

| Source | How Railtree copies it |
| --- | --- |
| Idle, with PostgreSQL 18+ clone support and untranslated messages. Railtree sets `lc_messages` to `C` for its own session where the user may; otherwise set it to `C` or `POSIX` on the server | Requests [copy-on-write](https://www.postgresql.org/docs/18/runtime-config-resource.html#GUC-FILE-COPY-METHOD) using `file_copy_method = clone` and `STRATEGY = FILE_COPY`. Actual disk sharing depends on the filesystem. |
| Idle, without clone support or with other message locales | Uses an ordinary template copy. This avoids guessing whether a translated error means the filesystem lacks cloning support. Railtree also retries with an ordinary copy when it recognizes that error. |
| In use, including by the main app | Stops setup and lists the connected sessions so a large database doesn't silently fall back to a slow dump. Close those sessions and retry, or set `clone_on_busy: dump` to stream `pg_dump` into `pg_restore` without disconnecting clients (requires compatible PostgreSQL client tools on your PATH). |

Idle sources still use copy-on-write or ordinary template copies, existing
worktree databases are kept even while the source is busy, and `--reset` checks
before dropping databases.

Allow space for a full copy. Setup reports the method used for each database.
Both copy paths preserve the source encoding and locale. The dump tools inherit
libpq environment settings from the verified connection, including the SSL
certificate, key, and root certificate paths.
If copying fails, fix the reported problem and rerun `bin/worktree --skip-server`.
Railtree publishes each copy only after verifying it. A forced process kill can
leave a temporary database named `railtree_clone_<random>` for manual review.
If the copy lacks Rails' migration table and the branch has a schema dump,
Railtree stops before Rails can reload that schema over copied rows. Check the
source's migration history before retrying.

Cloning requires conventional Railtree names, one local PostgreSQL server, and
Rails development metadata in the source. For `myapp_development`, use
`name: myapp` in `config/worktree.yml`, even if the worktree directory has
a different name. The connecting user must own the
source, be able to create databases, connect to `postgres`, and read
`pg_catalog.pg_control_system()`. Replicas, external databases, `database: false`,
and `setup_command` are incompatible with cloning selected roles.

Pruning is optional. With `prune: true`, include additional cloned roles in
`databases` as well. If your application uses `before_database_drop`, use Railtree
0.2.1 or later on every branch that clones or cleans up the primary. Provide
`prepare_primary_clone` to clear references to resources owned by the source.
For example, a photo app might delete stored images during cleanup. Clear
the storage keys in the copy so cleanup only deletes images added in that
worktree.

```ruby
# config/environments/development.rb
config.railtree.prepare_primary_clone = ->(connection) {
  connection.execute("UPDATE photos SET storage_key = NULL")
}
config.railtree.before_database_drop = -> { Photo.delete_stored_images }
```

In this example, `Photo.delete_stored_images` skips photos with no storage key.

Railtree runs `prepare_primary_clone` once on the verified temporary primary,
before renaming it or running migrations. Use the supplied connection and
the source schema. Avoid model callbacks and external side effects. Clear
every reference that could let the copy act on shared resources, including
references in queued work. Raise or return `false` to discard the copy and
stop setup.

Cleanup checks the registration and Rails metadata for this database and
schema search path. For a copy prepared by a hook, the cleanup branch must
also define that hook. For a [seeded copy](#reuse-clean-seeds) made under
`seeded_template_safe_to_copy = true` without a hook, the cleanup branch must
also declare the template safe. Adding either setting later cannot authorize
cleanup of a previously unprepared copy.

Upgrade branches that run cleanup to Railtree 0.2.0 or later before cloning
the primary. Railtree marks the checkout and any existing registration before
publishing the copy. Older clients reject the marker or registry and stop cleanup
for that app, including unrelated worktrees. Use a current checkout to prune
after removal. Keep the markers and registry intact.

## Sessions and URLs

Railtree suffixes the configured session key in linked development checkouts. It preserves the
session store and cookie options and skips API-only apps and disabled sessions. Use
`Railtree.suffixed(:session_id)` for your own authentication cookies. Use `Railtree.identity`
to namespace external resources such as Redis keys or job queues. Railtree leaves those
resources to the application.

The Railtie merges the local host, port, and protocol into route and mailer URL defaults.
In the main checkout this applies when you set `PORT` or enable Portless.
Disable individual integrations in your Rails configuration as needed.

```ruby
config.railtree.urls = false          # Keep existing route, host and mailer settings
config.railtree.mailer = false        # Keep only the mailer settings
config.railtree.session_store = false # Keep the session key unchanged
```

Other helpers include `Railtree.current` (the linked worktree or nil), `Railtree.app_url`
(a URI), and `Railtree.url_options`.

## Optional integrations

Choose flags on the first install. For example, run
`bin/rails generate railtree:install --portless --codex`. Rerunning preserves existing files.
Set options in an existing `config/worktree.yml` directly.

| Flag | Effect |
| --- | --- |
| `--portless` | Sets `portless: true` for named URLs through [Portless](https://portless.sh). Requires Node.js 24+ and `npm install -g portless@0.15.11`. |
| `--orca` | Adds `orca.yaml` with a setup hook and, with `--prune`, an archive hook. |
| `--codex` | Adds a setup command to a new `.codex/environments/environment.toml`. |
| `--claude` | Adds a session hook to `.claude/settings.json`, creates `.worktreeinclude` if missing, and updates an existing `.gitignore`. |
| `--database-strategy=STRATEGY` | Choose `fresh` (default), `clone`, or `seeded`. |
| `--prune` | Enables verified local PostgreSQL cleanup. |

The generated integrations assume the agent runs from the app directory. For repository-level
hooks in a monorepo, call the relevant app's `bin/worktree` from its directory.

## Configuration

Railtree links missing files from the main checkout, runs `bin/setup --skip-server` if the script
advertises that flag, and otherwise runs `bin/rails db:prepare` for database-backed apps.
It prepares test databases separately in linked development checkouts.

```yaml
# config/worktree.yml
name: myapp
link_files: [config/master.key]
require_master_key: false
seed: false
notes: ["Start jobs in another terminal with bin/jobs"]
# Optional overrides
# setup_command: [bin/prepare-worktree]
# server_command: [bin/foreman, start, -f, Procfile.dev]
```

Use argument arrays for custom commands. A setup override owns all preparation, including
development and test databases and any seeding. It must exit successfully before the server
starts. Implement resets in your script when using a custom setup command. For Docker or
a process manager, forward `PORT` to the web process and expose the same port locally.

If `bin/dev` already starts Portless, set `server_command: [bin/rails, server]`
and `portless: true`. This lets `bin/worktree` launch Rails through Portless once.
Keep any Rails options needed by both launchers in the shared command.

With `prune: true`, the custom command must run `bin/rails db:prepare` or `bin/rails db:reset`
with Railtree's environment intact. Railtree checks the PostgreSQL registration for this run
before marking the checkout ready. Running only `db:create` and `db:migrate` leaves it unregistered.

## bin/worktree

```
bin/worktree                 set up, then start the server
bin/worktree --server        start the server without setup
bin/worktree --skip-server   set up only
bin/worktree --reset         rebuild development and test databases
bin/worktree --agent-hook    set up a linked worktree once; no-op elsewhere
bin/worktree prune           remove registered orphan databases from this clone
bin/worktree archive         remove this linked checkout's databases before removal
```

`--agent-hook` sends progress to stderr and a summary (identity, URL) to stdout, which Claude
Code adds to the session context. Each app records successful setup in the worktree's Git
directory. The hook skips apps already set up by Orca, Codex, or by hand.

## Agent notes

- **Claude Code**: `SessionStart` covers `claude --worktree` sessions. It does not run when a
  session moves into a worktree mid-run or for subagent worktrees; run `bin/worktree --skip-server`
  there. Add `.claude/worktrees/` to `.gitignore` (the generator does).
- **Codex**: worktrees live in `~/.codex/worktrees` on a detached `HEAD`. The setup script finds the
  main checkout through `git worktree list`.
- **Orca**: `setupAgentStartupPolicy: wait-for-setup` holds the agent until setup succeeds.

## PostgreSQL cleanup

Automatic pruning is off by default. For a new app, enable it with

```bash
bin/rails generate railtree:install --app-name myapp --prune
```

The app must use the PostgreSQL adapter with its own `pg` gem. SQLite apps can continue
using the normal setup and isolation features without installing `pg`. Leave pruning off
for SQLite and other adapters. Pruning requires the conventional `Railtree.database`
names for the development primary, additional development roles, and a single test database.
List every additional development role in `databases` before setup. Roles listed in
`external_databases` are left alone, including one that shares a worktree database, such
as a cache role on the primary. For custom database names or replicas, leave pruning disabled.

### Enabling cleanup after installation

Set `prune: true` in `config/worktree.yml` and configure the callback below if the app
needs to release external resources. For Orca, add the archive script to `orca.yaml`.

```yaml
scripts:
  setup: |
    #!/usr/bin/env bash
    bin/worktree --skip-server
  archive: |
    #!/usr/bin/env bash
    bin/worktree archive
setupAgentStartupPolicy: wait-for-setup
```

Run `bin/worktree --skip-server` in each linked checkout against its original PostgreSQL
cluster. This records the cluster and roles during Rails database preparation. Do this **before**
removing the checkout. A main-checkout `bin/worktree prune` can discover live paths
and delete verified orphans, but cannot establish which cluster another checkout used.

If a checkout was removed before its cluster was recorded, cleanup retains its
registration and reports the missing server information. Review its databases manually.
Unregistered databases are also left alone. Setup cannot distinguish an unregistered
previous occupant of a path from an existing checkout on first rollout.

### Lifecycle

Before removing a linked checkout, stop its servers, workers and database clients, then
run `bin/worktree archive` inside it. This deletes its databases and clears the setup
marker. It refuses the main checkout and never removes files from the working tree.

You can run `archive` manually and then let Orca run it again. The registration keeps
the original PostgreSQL cluster and roles. If the databases are already absent on that
cluster, the command succeeds without repeating the callback. A missing or mismatched
cluster still stops cleanup. To resume work instead, run `bin/worktree --skip-server`
to prepare the databases again.

After the checkout disappears from Git and disk, the next prune verifies the database
set is gone and removes the registration.
Orca can skip the archive hook during automatic deletion. Run `bin/worktree prune` from
any checkout for immediate cleanup. Both explicit commands require development and
can clean up previously prepared registrations even after automatic pruning is disabled.

With `prune: true`, linked development setup registers checkouts after linking credentials
and prunes before `bin/setup` can run `db:prepare`. It skips the extra Rails boot when
there are no candidates. A completed `--agent-hook` remains a no-op. Direct calls to
`bin/setup` bypass this feature.

Each clone records canonical checkout paths, database identities, instance UUIDs,
PostgreSQL cluster identifiers and prepared development roles in
`<name>-worktrees.json` in Git's common directory. Updates use a lock and atomic writes.
The corresponding `<name>-instance` marker lives in each checkout's Git directory.
Rerunning setup or switching branches preserves data and remembers roles prepared
on earlier branches. Only setup inside a replacement checkout can reclaim databases
registered to the previous instance at the same path.

### Before dropping databases

To release resources recorded in the development primary, set a zero-argument callback
in `config/environments/development.rb`. For example, a photo app could use

```ruby
config.railtree.before_database_drop = -> { Photo.delete_stored_images }
```

Cleanup boots the calling checkout's code in development. After validating the set, it
calls the hook once for the set before any drop. Models that inherit the application's
primary connection use the targeted worktree's database. Models with independent
connections keep those connections. The original primary configuration is restored
afterward. Raise on failure to retain the databases and registration for retry.

Make the callback safe to retry and tolerant of older schemas. An interruption after
the callback but before the first drop can repeat it. The primary is dropped first.
If it is already absent, cleanup skips the callback and verifies any remaining databases.
This hook runs during worktree cleanup and when resetting a copy, including
one created by a one-time override. Ordinary Rails database tasks and resets
of fresh databases keep their existing behavior.

### Safety and troubleshooting

- Prune requires both Git and the filesystem to confirm removal. It skips unregistered
  names, including databases from other clones. A missing directory still listed by Git
  is preserved. Inspect `git worktree list --porcelain` and resolve stale worktree records
  before retrying. Preserve registry files and instance markers.
- Only exact names from `Railtree.database` are eligible, covering the linked
  development primary, the registered development roles, test, and numeric test workers
  such as `_test_0` and `_test_15`. Main and production databases are excluded.
- Development and test must share one local PostgreSQL server on a Unix socket or
  loopback address. Setup and cleanup need access to the `postgres` maintenance database
  and permission to read `pg_catalog.pg_control_system()`. Cleanup checks the cluster
  identifier on every connection, including when the server has no matching databases.
  If the cluster changed, restore the original connection settings and retry.
- When Rails creates an empty database without migrations or a schema dump, worktree
  setup initializes its Rails environment metadata. It never backfills missing metadata
  on an existing database.
- Every existing target must have matching Rails environment metadata. Missing or
  unexpected metadata, an active connection, or changed ownership prevents cleanup.
  The gem rechecks the inventory and never terminates sessions. Investigate the reported
  database before retrying.
- Failed registrations remain available for retry. An unrelated orphan failure warns
  during setup. A failed replacement stops setup before migrations. Explicit cleanup
  exits nonzero on failure. Retry `bin/worktree prune` for orphans, `bin/worktree archive`
  for a live checkout, or `bin/worktree --skip-server` for a replacement.

For apps without worktree cleanup, the manual Rails alternative from a **linked
checkout only** is

```bash
bin/rails db:drop
RAILS_ENV=test bin/rails db:drop
```

## Development

Install the PostgreSQL tools (including `pg_config`) and MySQL server (`mysqld`) for
integration tests. The suite starts disposable socket-only servers in temporary directories. No existing application server or database is needed.
Integration tests skip locally when the tools are missing and are required in CI.

```bash
bundle install
bundle exec rake test
ruby script/verify-package
```

To run the same suite in four processes as CI does, use
`bundle exec ruby script/parallel-test`. Each worker starts its own disposable
PostgreSQL server when needed.

## Releasing

1. Update `Railtree::VERSION` and add a matching `## X.Y.Z` section to [the changelog](CHANGELOG.md).
   Merge the reviewed changes into `main` after CI passes.
2. Run [Release](https://github.com/justinko/railtree/actions/workflows/release.yml) on `main`
   with the exact version, for example `0.1.0`. The workflow tests the selected commit on
   both Rails versions and installs the built gem in a fresh app.
3. Check [RubyGems](https://rubygems.org/gems/railtree) and the
   [GitHub release](https://github.com/justinko/railtree/releases). The workflow verifies
   the published checksum before creating the tag and release.

The `release` environment allows only `main`. RubyGems trusts `justinko/railtree`,
`release.yml`, and that environment through [trusted publishing](https://guides.rubygems.org/trusted-publishing/).
For the first release, register a pending publisher for `railtree` and set the environment
variable `RUBYGEMS_OWNER_ID` in GitHub Actions to the numeric RubyGems account ID.
No stored RubyGems API key is needed.

If the upload succeeded but the GitHub release failed, rerun the failed job on the same
workflow run. It reuses the verified artifact, skips an identical published version,
and refuses a different checksum or a tag pointing to another commit.
