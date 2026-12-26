# Railtree

[![Gem Version](https://badge.fury.io/rb/railtree.svg)](https://rubygems.org/gems/railtree)
[![CI](https://github.com/justinko/railtree/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/justinko/railtree/actions/workflows/ci.yml)

Run multiple copies of your Rails app side by side, each with its own databases, cookies, and URL.

Railtree uses the Git checkout path to identify a worktree. Switching branches keeps the same
database and port. The main checkout keeps its existing database names. Production never inspects Git.

**Using Railtree 0.x?** Replace the old `bin/worktree` and configure
[`config/railtree.yml`](#configuration) before booting a linked checkout. Railtree 1.0
ignores `config/worktree.yml`, which can leave the checkout using the main databases.
See the [1.0 release notes](CHANGELOG.md#100) for other breaking changes.

## Quick start

Railtree requires Ruby 3.3+, Rails 8.0+, and Git. Add it to your Gemfile outside any environment group.

```ruby
gem "railtree"
```

```sh
bundle install
bin/rails generate railtree:install
```

The installer adds `config/railtree.yml` and an executable `bin/worktree`. It leaves existing
files in place, including `bin/dev`, `bin/setup`, and `config/database.yml`. Commit the Gemfile,
lockfile, and generated files so they're available in new worktrees.

Railtree scopes Redis caches, Redis-backed Action Cable channels and Active Job
queues by default. If you run separate workers, [configure their subscriptions](#redis-background-jobs-and-action-cable)
before starting them.

```sh
git worktree add -b feature ../myapp-feature
cd ../myapp-feature
bin/worktree
```

Railtree prepares the checkout, prints its URL, and starts your existing `bin/dev` or falls back
to `bin/rails server`. Linked worktrees use a URL like `http://feature-a1b2c3d4.shop.localhost:13452`
and a stable port in `server.port_range`
(`10000..29999` by default) for each linked app. The main checkout defaults to 3000. Override a
collision with `PORT=4100 bin/worktree`. Your launcher needs to honor `PORT`. Run
`bin/worktree server` to start again without setup.

For a monorepo, install and run Railtree in each Rails app directory. Use a distinct
`--app-name` per app. Linked files come from the same subdirectory in the main checkout.

Use the printed URL in each tab. Host-only cookies, including the separate signed
`session_id` cookie used by Rails authentication, stay on that hostname. Cookies
with an explicit parent domain can still be shared. If your client cannot resolve
subdomains of localhost, set `server.hostname: localhost` and use
`Railtree.suffixed(:session_id)` consistently when reading, setting and deleting
application cookies. Different ports alone share cookies. Portless takes precedence
when enabled.

### Choose a Portless service name

By default, Railtree uses the app's `name` with underscores changed to hyphens.
Set `server.service_name` to choose a different development hostname, for example
one that starts with a digit. This setting requires `server.portless: true`.

```yaml
# config/railtree.yml
name: app123

server:
  portless: true
  service_name: 123app
  command: [bin/rails, server]
```

With Portless's default domain, the main checkout uses `123app.localhost` and
a linked checkout uses a host like `feature-a1b2c3d4.123app.localhost`.
The main development database remains `app123_development`. Changing the
service name leaves database names, queue prefixes, session cookie keys and
other resource namespaces unchanged.

You can also use dotted names like `api.123app`. Each label between dots can
have up to 63 characters. Quote numeric names such as
`"123"` so YAML reads them as strings. Railtree trims whitespace, lowercases
the host and removes any HTTP(S) scheme, path and `.localhost` suffix before
adding the checkout prefix. Portless resolves the final URL.

### Secondary servers

For secondary servers, list service names in `server.services`. For example,
`services: [vite, api-docs]` exports `VITE_PORT` and `API_DOCS_PORT` to your
launcher. Supply those variables to override the defaults. Railtree checks
for duplicate and occupied ports before launch. Your processes still have to
bind them. Portless allocates its own primary port.

### Pass arguments to the server

Use `--` to pass arguments to the launcher without running setup. Railtree appends
the arguments to the configured command or the default launcher.

```sh
bin/worktree server -- --binding 127.0.0.1 --pid "tmp/server pid"
```

Railtree only starts servers in development and manages the port used by the
checkout URL. It rejects forwarded `-e`/`--environment` and `-p`/`--port` options
for all launchers, including `bin/dev`. To choose a local port, run
`PORT=4100 bin/worktree server`. With Portless, let the proxy assign the port.

If you want `bin/dev` to start Rails through Railtree, **set the server command
first** in `config/railtree.yml`. Otherwise Railtree will select `bin/dev` as the
launcher and the wrapper will call itself.

```yaml
server:
  command: [bin/rails, server]
```

Then save this wrapper as `bin/dev` and make it executable.

```sh
#!/bin/sh
exec "$(dirname "$0")/worktree" server -- "$@"
```

Now `bin/dev --binding 127.0.0.1` works with or without Portless.

### Read ports before Rails boots

If you run a Ruby launcher such as `bin/dev` directly and it boots Rails in the
same process, read the checkout's port before loading the application.

```ruby
require "bundler/setup"
require "railtree/server"

ENV["PORT"] = Railtree.port.to_s
ENV["VITE_PORT"] = Railtree.port(:vite).to_s # deterministic secondary port
```

Run this from the Rails app directory or pass `root:` to `Railtree.port`.
It returns the same integer port as the local launcher and honors explicit
`PORT` (or `<SERVICE>_PORT` for named services). Your server still needs to bind
the port. The helper neither reserves it nor starts Portless. For a proxy URL,
use `bin/worktree server` and let your launcher use the port assigned by Portless.

Use `require "railtree/server"`, `require "railtree/setup"`, or `require "railtree/cli"`
before boot. Leave `require "railtree"` to Rails' normal `Bundler.require` so Railtree
can register its database, session, and URL hooks.

## Database isolation

Linked worktrees apply these rules in development and test during Rails boot and database tasks.
No edits to a standard Rails database configuration are required.

| Configuration | Behavior |
| --- | --- |
| SQLite | Keeps local paths such as `storage/development.sqlite3` and in-memory databases. Rejects files outside this checkout. |
| PostgreSQL, MySQL (mysql2 or Trilogy) | Adds the worktree identity to each database name. For example, `myapp_development` becomes `myapp_feature_a1b2c3d4_development` and `analytics_development` becomes `analytics_feature_a1b2c3d4_development`. |
| Multiple databases | Replicas naming the same database follow their writer. Boot stops if different source names map to one worktree database. |
| External database | To share an unmanaged connection, set `database_tasks: false` on it and list its role under `database.external`. The app can still write to it. |
| No Active Record | The generator sets `database: false` and Railtree skips its database tasks. |

Specify an adapter and database in each development and test configuration. Connection URLs
can supply credentials and hosts. By default, a URL that changes the target name or adapter stops boot.
URL-only configurations need explicit database settings. If you handle isolation yourself,
set `database: false`. This skips implicit `bin/setup` and database tasks and rejects
`bin/worktree reset`. Use `setup.command` for any preparation your app still needs.

Railtree reserves seven bytes for parallel test worker suffixes such as `_999999`.
The isolated test name can use up to 56 bytes on PostgreSQL and 57 on MySQL.
Development names retain the full 63 and 64 bytes respectively.

`Railtree.database("development")` and `Railtree.database("development", "queue")`
return conventional database names. Use the actual Active Record connection
configuration to inspect custom database names. PostgreSQL cleanup has stricter requirements below.

### Use another database for one command

To inspect a scratch database from a linked worktree, supply the URL inline
and start a Rails console, dbconsole, or runner without running setup.

```sh
DATABASE_URL=postgresql://localhost/scratch \
  bin/worktree exec console
```

To query a reporting replica, use an account with read-only permissions.

```sh
PRIMARY_DATABASE_URL=postgresql://reader@replica.example.test/reporting \
  bin/worktree exec runner 'puts Order.count'
```

The command selects `primary` by default. As in Rails, `PRIMARY_DATABASE_URL`
takes precedence over `DATABASE_URL`. Check for an exported primary URL before
using the fallback. Supply each named role's URL and select it explicitly.

```sh
QUEUE_DATABASE_URL=postgresql://localhost/scratch_jobs \
  bin/worktree exec --roles=queue console

DATABASE_URL=postgresql://localhost/scratch \
QUEUE_DATABASE_URL=postgresql://localhost/scratch_jobs \
  bin/worktree exec --roles=primary,queue runner 'puts Order.count'
```

#### Use native Rails commands

For console, runner, and dbconsole, list the roles that may accept database URLs in
`config/railtree.yml`. The default is an empty list. No binstub changes are needed.

```yaml
database:
  url_overrides: [primary, queue]
```

```sh
DATABASE_URL=postgresql://localhost/scratch bin/rails console
PRIMARY_DATABASE_URL=postgresql://reader@replica.example.test/reporting \
  bin/rails runner 'puts Order.count'
QUEUE_DATABASE_URL=postgresql://localhost/scratch_jobs bin/rails dbconsole --database=queue
```

Railtree checks each listed role for a URL containing a database name. It warns
on stderr with the selected roles. **Exported URLs apply to every matching
invocation**, so prefer inline assignments. `PRIMARY_DATABASE_URL` takes precedence
over `DATABASE_URL`. To select roles explicitly, use `bin/worktree exec` as above.
Its selection is independent of `database.url_overrides`.

#### Use another database for a development server

To compare two checkouts against the same records or debug a large dataset,
list the server roles in `config/railtree.yml`. This list defaults to empty
and is independent of `database.url_overrides`.

```yaml
database:
  server_url_overrides: [primary]
```

In a linked worktree, start a development server with either command.

```sh
DATABASE_URL=postgresql://localhost/scratch bin/rails server
DATABASE_URL=postgresql://localhost/scratch bin/worktree server
```

Railtree recognizes `bin/rails server` (or `s`) and launchers such as Pitchfork
that boot Rails directly from the app's root `config.ru`. If `bin/dev` starts
several processes, set the URL on the web process only. Otherwise workers
and other processes can inherit it before Rails boots.

**Requests can write to the selected database.** Use an inline assignment
because an exported URL applies to every matching server boot. Restart without
the URL to return to the worktree database. Run `bin/worktree setup` separately
without the override.

#### How overrides work

`console`, `runner`, and `dbconsole` support overrides in development or test
(`runner -e test`). Each selected role must already have an adapter and database
in the active environment in `config/database.yml`. Use the same PostgreSQL,
mysql2, or Trilogy adapter and omit an explicit `url:` on that role. PostgreSQL
database names must fit in 63 bytes after URL decoding. For Trilogy, a host in
the override URL replaces the socket inherited from `database.yml`. Replica
and external database protections still apply. Other roles keep their usual
targets, including any separate reader for the original writer.

Railtree removes the selected URL variables from the command's environment and
Bundler's saved environment so new commands don't inherit them, even inside
`Bundler.with_unbundled_env`. Forked server workers still use the app's loaded
database configuration. If Bundler would restore a selected URL, Railtree stops
the command. The parent shell keeps its exported variables.

If you only need a host or credentials, omit the database name and use ordinary
Rails commands, for example `DATABASE_URL=postgresql://localhost bin/rails console`.

Railtree excludes selected roles from database tasks and blocks Rails task
loading and worktree database management during the command. Tests and Rake
tasks keep normal worktree isolation. Run migrations,
seeds, tests, setup, resets, copying, template maintenance, and cleanup separately.
For linked setup and for archive or prune, remove database names and task or
replica settings from environment URLs before starting.

**Application code can still write.** Initializers, console input, runner scripts,
and direct database calls have the account's permissions. Selecting a replica
doesn't enforce read-only access. The command doesn't register the target for
cleanup or change existing registrations.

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

Leave the strategy unconfigured, or set this in `config/railtree.yml`.

```yaml
database:
  strategy: fresh
```

A new worktree follows your usual setup. With standard Rails preparation,
Rails runs seeds when it initializes a database with seeding enabled.
An existing database keeps its records. Set `setup.seed: true` to run an explicit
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
edit `config/railtree.yml`.

```yaml
database:
  strategy: seeded
  seeded:
    # seed_file: db/railtree_seeds.rb  # Optional dedicated template seed file
    dependencies: [lib/catalog, data/books.csv] # Optional files or directories
    max_age: 7d                                 # Optional, no expiry by default
    cache_size: 3                               # Optional, 1..10 (default 3)
```

The first linked checkout builds a temporary PostgreSQL database from the
development primary's Ruby schema dump, applies outstanding migrations, runs
the configured template seed file (`db/seeds.rb` by default), and disables
connections to the finished template. It then copies that template to the checkout.
A warm setup skips the build, even if the main app is running. The main database
can be absent. Each copy has independent rows and sequences. Other writers and
tests follow normal Rails setup.

Use the same local PostgreSQL permissions and conventional names as for
[development clones](#clone-development-data-from-postgresql). Keep seeds
deterministic and confined to the primary. To combine reusable template seeds
with per-checkout provisioning, set `setup.seed: true` and put **only reusable records**
in `database.seeded.seed_file` (defaulting to `db/railtree_seeds.rb` when `setup.seed: true`).
Railtree uses that file to build the template and runs the ordinary `db:seed` on each
checkout setup. Make that step idempotent.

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

Railtree uses `database.seeded.cache_size` slots (default 3) for new fingerprints per
repository, application name, and PostgreSQL cluster. When those slots are full,
a new fingerprint replaces the least recently used template in those slots.
Lowering the limit preserves templates in higher slots. Worktrees can still reuse
them, `template status` counts them, and `template remove` clears every verified slot.

The fingerprint covers the schema, migrations, `db/seeds.rb`, files under
`db/seeds/`, any custom `seed_file`, `Gemfile.lock`, declared `dependencies`,
Rails and PostgreSQL versions, and database settings. List app-relative
paths in `database.seeded.dependencies` for other helpers and data. Set
`database.seeded.max_age` to a positive duration (`30s`, `15m`, `12h`, `7d`) to
limit reuse. Age runs from the original build, even after repeated copies. An
expired match is rebuilt in place.

Run these in a linked checkout with the seeded strategy enabled.

```sh
bin/worktree template status   # current fingerprint's state and cache occupancy
bin/worktree template refresh  # rebuild just this fingerprint, even when current
bin/worktree template remove   # remove all verified templates and their files
```

Status reports `missing` for an empty cache, `stale` if only other
fingerprints are cached, or `current` or `expired` for a match. Checking
status leaves the eviction order unchanged. Refresh follows the same
eviction rules as setup. Removal skips any database Railtree cannot verify
and reports an error. Clear the cache before deleting the repository.

### Override one checkout

```sh
bin/worktree setup --strategy=clone
bin/worktree setup --strategy=fresh
bin/worktree reset --strategy=seeded
```

An override applies to this invocation in a linked development checkout.
Changing strategies uses that strategy's default options. Ordinary setup
keeps existing databases. Use `bin/worktree reset` (or `bin/worktree setup --reset`)
only to discard the checkout's data and rebuild using the selected strategy.
Railtree checks the copy strategy's prerequisites before running cleanup callbacks
or dropping databases.

### Compare setup time

From a Railtree source checkout, `SAMPLES=3 TABLES=50 RECORDS=500 bundle exec ruby script/compare-templates`
times a fictional catalog on a disposable server. The first seeded sample
includes the build. Use your own checkout timings to choose a strategy.

```sh
time bin/worktree setup
```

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
  dependencies: ["data/books.csv"]
)
```

The caller owns the checkout lock, registration, secondary databases, and
cleanup. Existing destinations are preserved. To include local files, pass
`artifacts:` with an object implementing `capture(connection, directory)` and
`restore(connection, directory)`.

## Clone development data from PostgreSQL

The installer suggests cloning when it detects a compatible local PostgreSQL
configuration. It checks the app's settings without connecting to the database.
To start new worktrees with the data in your main checkout, run
`bin/rails generate railtree:install --database-strategy=clone` on first install. For an existing
installation, add this setting to `config/railtree.yml`.

```yaml
database:
  strategy: clone
  clone:
    roles: [primary] # Optional, defaults to [primary]
    on_busy: fail    # fail (default) or dump
    copy_uploads: true # Copy local Active Storage files with the primary
```

Cloning is off by default. Leave queue and cache databases off `database.clone.roles`
to avoid replaying jobs or copying stale entries. Copied rows can still point to shared
external resources, including objects in remote storage. Railtree leaves Redis data alone.

In a linked checkout, `bin/worktree setup` and agent setup hooks copy each missing
destination before normal setup runs the branch's migrations. If the source doesn't
exist, Rails prepares that role normally. Rerunning setup keeps existing databases.
Test databases are prepared separately. `bin/worktree reset` rebuilds from the
selected source. An explicit `setup.seed: true` still runs seeds after setup.

| Source | How Railtree copies it |
| --- | --- |
| Idle, with PostgreSQL 18+ clone support and untranslated messages. Railtree sets `lc_messages` to `C` for its own session where the user may; otherwise set it to `C` or `POSIX` on the server | Requests [copy-on-write](https://www.postgresql.org/docs/18/runtime-config-resource.html#GUC-FILE-COPY-METHOD) using `file_copy_method = clone` and `STRATEGY = FILE_COPY`. Actual disk sharing depends on the filesystem. |
| Idle, without clone support or with other message locales | Uses an ordinary template copy. Railtree also retries with an ordinary copy when it recognizes an unsupported-filesystem error. |
| In use, including by the main app | Stops setup and lists the connected sessions so a large database doesn't silently fall back to a slow dump. Close those sessions and retry, or set `database.clone.on_busy: dump` to stream `pg_dump` into `pg_restore` without disconnecting clients (requires compatible PostgreSQL client tools on your PATH). |

Cloning requires conventional Railtree names, one local PostgreSQL server, and
Rails development metadata in the source. For `myapp_development`, use
`name: myapp` in `config/railtree.yml`, even if the worktree directory has
a different name. The connecting user must own the source, be able to create
databases, connect to `postgres`, and read `pg_catalog.pg_control_system()`.

### Local Active Storage uploads

Rails already keeps `storage/` and `tmp/` separate when they live under each
checkout's `Rails.root`. A database clone also needs the files behind its
attachment records. When Railtree clones the development primary, it copies
the local files referenced by the cloned Active Storage blobs, including
tracked variants. Edits and deletions in either checkout stay local.

Railtree reads the configured blob table and uses the worktree's Disk service
configuration to find the same app-relative paths in the main checkout. For a
Mirror service, it follows the primary that Rails uses for downloads. It skips
remote services, secondary mirrors, unrelated files, and caches. Allow space for a full
copy even on filesystems that support copy-on-write. Set
`database.clone.copy_uploads: false` to handle uploads yourself.

If neither checkout has the file, setup warns and continues. If only the
worktree has it, Railtree keeps it only when its size and checksum match the
blob record. A missing checksum in this case stops setup. Copy errors, symlinks,
disk roots outside the app, and conflicting files also stop setup. Move
conflicting files aside before retrying.

Rerunning setup keeps an existing database and skips copying. On
`bin/worktree reset`, Railtree checks the prepared temporary clone for upload
conflicts before dropping any checkout databases. It then fills in missing
local files and publishes that same clone.

### Preparing a cloned primary

If your application uses `before_database_drop`, provide `prepare_primary_clone`
to clear references to resources owned by the source.

```ruby
# config/environments/development.rb
config.railtree.prepare_primary_clone = ->(connection, _target) {
  connection.execute("UPDATE photos SET storage_key = NULL")
}
config.railtree.before_database_drop = ->(_connection, _target) { Photo.delete_stored_images }
```

Railtree runs `prepare_primary_clone` once on the verified temporary primary,
before copying uploads, renaming it, or running migrations. Use the supplied connection and
the source schema. Avoid model callbacks and external side effects. Raise or
return `false` to discard the copy and stop setup.

## Sessions, namespaces, and URLs

Railtree suffixes the configured session key in linked development checkouts. It preserves the
session store and cookie options and skips API-only apps and disabled sessions.

- `Railtree.suffixed(:session_id)` — appends the worktree identity in linked development checkouts (preserving `Symbol` vs `String`).
- `Railtree.namespace("cart", separator: ":")` — prefixes a custom key with the app, checkout and environment, e.g. `shop_main_development:cart`. Returns the original key outside configured development and test apps.
- `Railtree.linked?` / `Railtree.current` / `Railtree.identity` — inspect the current worktree.
- `Railtree.port` / `Railtree.port(:vite)` — deterministic local ports (usable before Rails boots).
- `Railtree.app_url` / `Railtree.url_options` / `Railtree.service_name` — inspect resolved URLs.

The Railtie merges the local host, port, and protocol into route and mailer URL defaults.
In the main checkout this applies when you set `PORT` or enable Portless.
Disable individual integrations in your Rails configuration as needed.

```ruby
config.railtree.urls = false           # Keep existing route, host, and mailer settings
config.railtree.mailer_urls = false    # Keep only the mailer settings
config.railtree.session_cookie = false # Keep the session key unchanged
```

### Redis, background jobs and Action Cable

Railtree enables `isolation.cache`, `isolation.action_cable` and `isolation.active_job`
in development and test, including on main. A configuration with only `name`
gets all three. Set an individual option to `false` if your app handles that
resource separately.

`Railtree.resource_namespace` combines the app name, checkout identity and
environment. For example, development might use `shop_feature_a1b2c3d4_development`
and main uses `shop_main_development`. It returns `nil` outside configured
development and test apps. Branch switches preserve the namespace.

| Resource | Behavior when enabled |
| --- | --- |
| Rails `:redis_cache_store` | Prefixes the existing namespace, including callable namespaces. Main gets its own scope so a normal `Rails.cache.clear` there preserves linked caches. |
| Action Cable with Redis | Prefixes the configured channel prefix for publishers and subscribers. |
| Active Job | Prepends the scope to the existing queue prefix using the configured delimiter. |
| Solid Cache, Solid Queue and Solid Cable | Use managed checkout-local database roles. Verify any custom connections separately. |
| Memory and file caches | Keep the existing stores. Place writable files under the checkout. |

Restart all processes together after changing these settings. Previous cache
keys and queued jobs remain under their original names. Avoid global Redis
flushes, explicit cache namespace overrides, and workers that subscribe to
every queue on a shared backend.

**Worker setup.** Configure each worker to subscribe to the same queues as
its producers. Drain or migrate outstanding jobs before changing queue names.
For example, pass these names to a worker that accepts a list of queues after
Rails boots.

```ruby
queues = %i[default reports].map { |name| Railtree.queue_name(name) }
```

For an external launcher, `bin/rails runner 'puts Railtree.queue_name(:reports)'`
prints the resolved queue name. Check class-specific queue overrides and jobs
submitted directly through your backend. Railtree cannot verify which workers
are running.

### Application-owned resources

Use the resource namespace in custom Redis keys, search indexes and sandbox
accounts. Route development email to a local sink and configure separate webhook
destinations. A copied database can contain real external identifiers. Review
those references in `prepare_primary_clone` before publishing the copy.

To provision a sandbox after successful preparation, set `setup.provision: true`
and define the callback in `config/environments/development.rb`. This opts into
one more Rails boot during linked development setup.

```ruby
config.railtree.after_setup = ->(target) {
  Sandbox.ensure_exists(target.resource_namespace)
}
config.railtree.before_database_drop = ->(connection, target) {
  Sandbox.release(target.resource_namespace)
}
```

Make both operations safe to retry. Raising or returning `false` from
`after_setup` leaves setup incomplete. Raise on cleanup failure. The drop
callback runs only during verified PostgreSQL cleanup or copy resets with an
existing primary. For other workflows, arrange separate cleanup. Both
`before_database_drop` and `prepare_primary_clone` receive `(connection, target)`.
The target exposes `app`, `identity`, `environment` and `resource_namespace`. During prune,
use the supplied target. The calling process may belong to another checkout.

## Optional integrations

Choose flags on the first install. For example, run
`bin/rails generate railtree:install --portless --codex`. Rerunning preserves existing files.
Set options in an existing `config/railtree.yml` directly.

| Flag | Effect |
| --- | --- |
| `--portless` | Sets `server.portless: true` for named URLs through [Portless](https://portless.sh). Requires Node.js 24+ and `npm install -g portless`. |
| `--orca` | Adds `orca.yaml` with a setup hook and, with `--prune`, an archive hook. |
| `--codex` | Adds a setup command to a new `.codex/environments/environment.toml`. |
| `--claude` | Adds a session hook to `.claude/settings.json`, creates `.worktreeinclude` if missing, and updates an existing `.gitignore`. |
| `--database-strategy=STRATEGY` | Choose `fresh` (default), `clone`, or `seeded`. |
| `--prune` | Enables verified local PostgreSQL cleanup. |

## Configuration

`config/railtree.yml` uses a strictly validated nested schema (unknown keys raise an error):

```yaml
# config/railtree.yml
name: myapp

server:
  hostname: worktree # or localhost
  services: [] # e.g. [vite]
  portless: false
  # service_name: 123app # requires portless: true
  port_range: [10000, 29999]
  # command: [bin/foreman, start, -f, Procfile.dev]

isolation:
  cache: true
  action_cable: true
  active_job: true

setup:
  provision: false
  link_files: [config/master.key]
  require_master_key: false
  seed: false
  notes: ["Start jobs in another terminal with bin/jobs"]
  # command: [bin/prepare-worktree]

database: # or `database: false` to disable isolation
  strategy: fresh # fresh | clone | seeded
  prune: false
  external: []
  url_overrides: [] # Roles allowed to use database URLs in Rails console, runner, and dbconsole
  server_url_overrides: [] # Roles allowed to use database URLs in development servers
  # clone:
  #   roles: [primary]
  #   on_busy: fail # fail | dump
  #   copy_uploads: true
  # seeded:
  #   seed_file: db/railtree_seeds.rb
  #   dependencies: []
  #   max_age: 7d
  #   cache_size: 3
```

Use argument arrays for custom commands. A `setup.command` override owns all preparation,
including development and test databases and any seeding. It must exit successfully before
the server starts. Implement resets in your script when using a custom setup command.
With `database.prune: true`, the custom command must run `bin/rails db:prepare` or
`bin/rails db:reset` with Railtree's environment intact.

## bin/worktree

```
bin/worktree                                  set up, then start the server
bin/worktree up [--strategy=S] [--reset]      same, with optional setup flags
bin/worktree setup [--strategy=S] [--reset]   set up only
bin/worktree server [-- args...]              start the server without setup and forward args
bin/worktree reset [--strategy=S]             rebuild development and test databases
bin/worktree prune [--dry-run]                remove (or preview) registered orphan databases
bin/worktree archive                          remove this linked checkout's databases
bin/worktree template status|refresh|remove   inspect, rebuild, or clear seeded templates
bin/worktree exec [--roles=R] console|runner|dbconsole [args...]
bin/worktree adopt IDENTITY                   accept reviewed data at a reused path
bin/worktree doctor [--json] [--strict]       check database and service isolation
bin/worktree info [--json]                    print identity, port, URL, and database estimates
bin/worktree hook                             set up a linked worktree once; no-op elsewhere
bin/worktree version                          print Railtree version
bin/worktree help                             show usage
```

`bin/worktree info` runs without booting Rails. It estimates conventional server
database names under `database.conventional_estimates` in JSON. SQLite paths and
custom database names can differ from these estimates.

`bin/worktree hook` sends progress to stderr and a summary (identity, URL) to stdout, which
Claude Code adds to the session context. Each app records successful setup under
`<git_dir>/railtree/<app>/setup`. The hook skips apps already set up by Orca, Codex, or by hand.

### Check isolation

Run `bin/worktree doctor` before starting servers. It checks checkout ownership,
port availability and resolved Rails configuration. It boots the app through
`bin/rails runner` without calling setup, provisioning or cleanup. Your normal
initializers still run. The report omits application output and connection URLs.
Use `RAILS_ENV=test bin/worktree doctor` to check test-specific overrides.

Errors exit nonzero. Warnings include shared or unknown settings and ports
already in use. Add `--strict` to fail on warnings too. With `--json`, read
`checks` (each with `status`, `check`, `message`), `warnings` and `errors`.
A pass covers the reported setting only. Review custom adapters, secondary
storage services and application-specific clients separately.

### Reusing a checkout path

Setup runs in development or test. Starting servers requires development.
Reset requires a linked development checkout. Keep `config/railtree.yml` on
each branch once the linked application has booted with database isolation.
Use `setup.link_files` only for app-relative configuration files. Keep logs,
temporary files, databases and uploads local.

Railtree records the checkout instance in Git even with pruning off. If you
remove a worktree and reuse its path, a direct boot or migration stops before
using the previous instance's recorded databases. With verified PostgreSQL
pruning, run `bin/worktree setup` to clean up the previous instance.

Otherwise use a fresh path, or review all existing databases and external
resources for that identity. To intentionally reuse them, run
`bin/worktree adopt IDENTITY` with the exact identity from `bin/worktree info`,
then run setup. Adoption leaves the data in place. It cannot override a
registered PostgreSQL cluster. The first run cannot identify databases left
by a checkout that never recorded ownership. Review those before upgrading.

## Agent notes

- **Claude Code**: `SessionStart` covers `claude --worktree` sessions. It does not run when a
  session moves into a worktree mid-run or for subagent worktrees; run `bin/worktree setup`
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
Managed development roles are **discovered automatically** from `config/database.yml` during
setup and recorded in the checkout's registry entry. Roles listed in `database.external`
(with `database_tasks: false`) are skipped. For custom database names or replicas, leave
pruning disabled.

### Enabling cleanup after installation

Set `database.prune: true` in `config/railtree.yml` and configure the callback below if the app
needs to release external resources. For Orca, add the archive script to `orca.yaml`.

```yaml
scripts:
  setup: |
    #!/usr/bin/env bash
    bin/worktree setup
  archive: |
    #!/usr/bin/env bash
    bin/worktree archive
setupAgentStartupPolicy: wait-for-setup
```

Run `bin/worktree setup` in each linked checkout against its original PostgreSQL
cluster. This records the cluster and discovered roles during Rails database preparation.

### Lifecycle

Before removing a linked checkout, stop its servers, workers, and database clients, then
run `bin/worktree archive` inside it. This deletes its databases and clears the setup
marker. It refuses the main checkout and never removes files from the working tree.

After the checkout disappears from Git and disk, run `bin/worktree prune --dry-run` to
preview orphan databases or `bin/worktree prune` to remove them and clear the registration.

Each clone records versioned JSON registrations in `<common_dir>/railtree/<app>/registry.json`
with an exclusive lock and atomic writes. Per-checkout instance and clone state lives in
`<git_dir>/railtree/<app>/checkout.json`.

### Before dropping databases

To release resources recorded in the development primary, set a callback in
`config/environments/development.rb`. Railtree passes the verified database
connection and the checkout that owns it.

```ruby
config.railtree.before_database_drop = ->(connection, target) {
  keys = connection.select_values("SELECT storage_key FROM photos WHERE storage_key IS NOT NULL")
  StorageClient.delete_all(keys, namespace: target.resource_namespace)
}
```

Cleanup boots the calling checkout's code in development. After validating the set, it
calls the hook once for the set before any drop. Models that inherit the application's
primary connection use the targeted worktree's database, and the original primary
configuration is restored afterward. Raise on failure to retain the databases and
registration for retry.

### Safety and troubleshooting

- Prune requires both Git and the filesystem to confirm removal. It skips unregistered
  names, including databases from other clones. A missing directory still listed by Git
  is preserved.
- Only exact names from `Railtree.database` are eligible, covering the linked
  development primary, the recorded development roles, test, and numeric test workers
  such as `_test_0` and `_test_15`. Main and production databases are excluded.
- Development and test must share one local PostgreSQL server on a Unix socket or
  loopback address. Setup and cleanup need access to the `postgres` maintenance database
  and permission to read `pg_catalog.pg_control_system()`.
- Every existing target must have matching Rails environment metadata. Missing or
  unexpected metadata, an active connection, or changed ownership prevents cleanup.
  The gem rechecks the inventory and never terminates sessions.

## Versioning

Starting with 1.0.0, Railtree follows [Semantic Versioning](https://semver.org/).
Patch releases fix bugs, minor releases add backward-compatible features, and
breaking changes require a new major version.

The public API covers the documented generator options, `bin/worktree` commands,
flags and JSON fields, configuration settings, Ruby helpers and callbacks.
It also covers how Railtree identifies checkouts and names their databases.
Scripts should use `info --json` or `doctor --json`. Human-readable output and
internal files under Git's directory can change between releases.

## Development

Install the PostgreSQL tools (including `pg_config`), MySQL server (`mysqld`),
Redis server and Chrome for integration tests. The suite starts disposable socket-only servers in temporary directories. No existing application server or database is needed.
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
   with the exact version, for example `1.0.0`. The workflow tests the selected commit on
   both Rails versions and installs the built gem in a fresh app.
3. Check [RubyGems](https://rubygems.org/gems/railtree) and the
   [GitHub release](https://github.com/justinko/railtree/releases). The workflow verifies
   the published checksum before creating the tag and release.
