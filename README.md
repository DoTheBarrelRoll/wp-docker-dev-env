# Local WordPress Dev Environment

Scaffolds local WordPress sites with Docker: nginx, PHP-FPM and MariaDB behind a
shared Traefik proxy, with a trusted `mkcert` certificate for any `.test` domain.
Single sites and multisite networks.

## Features

- **Nginx + PHP-FPM.** `wordpress:fpm` and `nginx:alpine` instead of the Apache image.
- **Automated local SSL.** `create-site.sh` issues an `mkcert` certificate for the domain and its wildcard, stores it in `traefik/certs/` and registers it in `dynamic_conf.yaml`.
- **Traefik reverse proxy.** One gateway for every project, each on its own domain, with plain HTTP redirected to HTTPS.
- **Mail never leaves the machine.** Every site gets a Mailpit inbox and an mu-plugin that routes all outgoing mail into it, so a production database imported locally cannot email real people.
- **Debug ready.** `WP_DEBUG` logging to `src/wp-content/debug.log`, `SCRIPT_DEBUG`, raised PHP limits, and opcache picking up file changes immediately.
- **Outbound traffic survives a VPN.** A forward proxy in the shared stack carries everything the site containers send out, so WP Migrate, plugin installs and Composer keep working while a VPN client owns the machine's default route.
- **Per-site environment variables.** A `.env` in the project directory reaches PHP-FPM and WP-CLI, for themes and plugins that read keys with `getenv()`. It lives outside the webroot and outside version control.
- **Isolated databases.** One named volume per project, `${SITE_NAME}_db_data`, surviving restarts.
- **Multisite.** `--multisite` scaffolds a subdomain or subdirectory network, including the router rule, the nginx rewrites and the network install.
- **Theme bootstrapping.** `setup-theme.sh` clones a theme from `github.com/redandbluefi`, writes its `.env` and `auth.json`, installs dependencies, builds the assets and activates it.
- **Sites that can be brought up to date.** Every site records what it is in its own `site.conf`, and `./create-site.sh --update` re-renders its configuration from that and the current templates. No question is asked twice, and the diff is shown before anything is written.

## Contents

- `create-site.sh` — creates a site. `--multisite[=subdomain|subdirectory]` makes it a network, `--update` re-renders an existing one.
- `setup-theme.sh` — clones a theme from `github.com/redandbluefi` into a site and gets it ready to run.
- `delete-site.sh` — removes a site, its database volume, its certificate and its Traefik entry.
- `pull-site.sh` — pulls a site's database and plugins from a server over SSH.
- `lib/site.sh` — what a site is made of, and how its project files are rendered. Sourced by all three scripts.
- `traefik/` — the shared stack: the Traefik reverse proxy and the egress proxy. `dynamic_conf.yaml` and `certs/` are generated and not in version control.
- `traefik/squid.conf` — the egress proxy, which carries the site containers' outbound HTTP and HTTPS.
- `traefik/templates/` — everything a new site is built from:
  - `wp-template.yaml` — the per-site Docker Compose stack.
  - `nginx.conf` — the per-site server block.
  - `uploads-proxy.conf` — optional fallback that redirects missing uploads to production.
  - `multisite-subdirectory.conf` — core path rewrites, included only by a subdirectory network.
  - `php-fpm-dev.ini`, `php-cli-dev.ini` — PHP overrides for the web and CLI containers.
  - `mu-dev-mail.php` — routes mail into Mailpit.
  - `mu-dev-multisite.php` — stores new subsites on https. Networks only.
  - `mu-dev-csp.php` — adds the production origin to the theme's `img-src` and `media-src`, so redirected uploads pass the CSP. Only with a production domain.
  - `composer.json`, `auth.json.example` — WP Migrate DB Pro installation.
  - `licenses.env.example` — where the ACF Pro license key goes.

## Prerequisites

- **Docker and Docker Compose v2.**
- **mkcert**, [installed](https://github.com/FiloSottile/mkcert#installation) and initialised with `mkcert -install`. This puts the local CA into the system and browser trust stores; without it the generated certificates are not trusted and `create-site.sh` refuses to run.
- **Composer**, for WP Migrate DB Pro and theme dependencies.
- **Node and pnpm**, for theme asset builds only. The themes currently need Node 22.18 and pnpm 10 or newer.
- **sudo**, to set ownership to `www-data` and to update `/etc/hosts`.

## Setup

### 1. Start the shared stack

```sh
cd traefik && docker compose up -d
```

This starts two containers: Traefik, which serves every site, and `egress-proxy`,
which carries what the sites send out, see
[Outbound connections](#outbound-connections). Both restart with Docker.

The `web-proxy` network and `dynamic_conf.yaml` are created by `create-site.sh`
when missing, so this step is only about getting the proxy itself running. The
dashboard is on <http://127.0.0.1:8080>, bound to loopback because the API runs
without authentication.

### 2. Add auth.json for WP Migrate DB Pro (optional)

```sh
cp traefik/templates/auth.json.example traefik/templates/auth.json
```

`create-site.sh` installs WP Migrate DB Pro with Composer when these credentials
are present. API keys come from
[your Delicious Brains account](https://deliciousbrains.com/my-account/settings/).
The file is git-ignored and is passed to Composer through the environment, so it
is never copied into the webroot.

### 3. Add the ACF Pro license (optional)

```sh
cp traefik/templates/licenses.env.example traefik/templates/licenses.env
```

Fill in `ACF_PRO_LICENSE`. `setup-theme.sh` writes it into each theme's own
`auth.json` together with the local site URL, which is what ACF's Composer
endpoint authenticates against. The file is git-ignored.

## Creating a site

```sh
./create-site.sh
```

The script asks for four things:

1. **Project directory name**, for example `my-blog`. Lowercase letters, digits, `-` and `_`.
2. **Domain**, for example `my-blog.test`. Use `.test`: RFC 6761 reserves it, so it can never be registered by anyone. A public TLD such as `.dev` may already belong to a stranger, and then the `/etc/hosts` entry is the only thing keeping your traffic off their server. Miss that entry and the request fails open, over HTTPS, against their valid certificate.
3. **Production domain** for the uploads fallback, optional. A bare hostname such as `example.com`.
4. **Theme repository slug** on `github.com/redandbluefi`, optional. Entering `eternia` clones `git@github.com:redandbluefi/eternia.git` and runs the theme setup.

It then generates the project, issues the certificate, installs plugins, starts
the stack, waits for the WordPress install, sets up the theme, fixes ownership,
and offers to add the `/etc/hosts` entry.

| | |
|---|---|
| Site | `https://my-blog.test` |
| Admin | `https://my-blog.test/wp-admin`, user `admin`, password `password` |
| Mail | `https://mail.my-blog.test` |
| Debug log | `my-blog/src/wp-content/debug.log` |

The answers are written to `my-blog/site.conf`, which is what the site is. Every
script reads it from then on, and re-running `./create-site.sh` over an existing
project offers each recorded answer back as the default, so getting a site back
onto the current templates is a matter of pressing return. Enter `-` to clear an
optional value.

Re-running the script rewrites the configuration files and leaves the database,
`.env` and `src/` alone.

## Updating a site

Templates change. A site generated last month does not pick that up by itself,
so re-render it from its manifest:

```sh
./create-site.sh --update my-blog            # one site
./create-site.sh --update --all              # every site
./create-site.sh --update --all --dry-run    # show the diffs, write nothing
```

This rewrites `docker-compose.yaml`, `nginx.conf`, the PHP ini files, the
mu-plugins and `src/composer.json`. It never touches the database volume,
`.env`, or anything else in `src/`. The diff is printed and confirmed before
anything is written, which matters for a project whose compose file was edited
by hand: those edits show up as removals, and you can answer no.

A site created before `site.conf` existed does not have one. The first
`--update` recovers the values from the files the site already has, the domain
from `nginx/nginx.conf`, the production domain from `nginx/configs/uploads-proxy.conf`,
the network type from `src/wp-config.php` and the theme from the checkout under
`src/wp-content/themes`, shows them, and records them once you agree. A project
with two theme checkouts cannot be told apart, so fill `THEME_SLUG` in yourself.

To change something about a site, edit its `site.conf` and re-run the update:

```ini
SITE_NAME=my-blog
DOMAIN=my-blog.test
PROD_DOMAIN=example.com
NETWORK_TYPE=
THEME_SLUG=eternia
```

`NETWORK_TYPE` is empty, `subdomain` or `subdirectory`. Changing the domain in
`site.conf` re-renders the router rule and the server block, but it does not
reissue the certificate or fix `/etc/hosts`; run `./create-site.sh` for that.

Containers keep the configuration they were created with, so finish with:

```sh
cd my-blog && docker compose up -d --force-recreate
```

## Multisite

```sh
./create-site.sh --multisite               # subdomain network
./create-site.sh --multisite=subdirectory  # subdirectory network
```

The prompts are the same. `wp core multisite-install` runs in place of
`wp core install` and writes the multisite constants into `src/wp-config.php`
itself, so they appear only once the network tables exist. The official image
generates `wp-config.php` only when it is missing, so those constants survive
restarts and a re-run of `create-site.sh`.

| | Subdomain | Subdirectory |
|---|---|---|
| Subsite address | `https://sub.my-blog.test` | `https://my-blog.test/sub/` |
| Traefik router | `Host()` plus a `HostRegexp()` matching every subdomain | unchanged |
| nginx | `server_name` widened to `*.my-blog.test` | core path rewrites included |
| `/etc/hosts` | one line per subsite | nothing to add |

TLS needs no work either way: the certificate covers `$DOMAIN` and `*.$DOMAIN`.

### Adding a subsite

```sh
cd my-blog
docker compose run --rm wp-cli wp site create --slug=sub
```

On a subdomain network the hostname also needs `127.0.0.1 sub.my-blog.test` in
`/etc/hosts`, because hosts files have no wildcards.

### Converting an existing site

Re-running `create-site.sh` with the flag added turns a single site into a
network, or set `NETWORK_TYPE` in the site's `site.conf` and run
`./create-site.sh --update`, which renders the same thing without starting
anything. The database and `src/` are left alone either way:
`wp core multisite-install` finds the single site tables already there and adds
the network tables and constants around them. Going the other way is refused
during creation, because regenerating a network's compose file as a single site
would put `WP_HOME` and `WP_SITEURL` back and pin every subsite to the main
domain.

### The site URL trade-off

A single site pins `WP_HOME` and `WP_SITEURL` in its compose file, which keeps it
on the local domain even right after a production database import. A network
reads every site URL from its own tables, so `create-site.sh` leaves those
constants out and the local URLs have to come from a search and replace instead:

```sh
docker compose run --rm wp-cli wp search-replace 'example.com' 'my-blog.test' --network
```

Replace the bare domain rather than the full URL, so that subsite hostnames and
paths are rewritten too. `DOMAIN_CURRENT_SITE` in `src/wp-config.php` keeps
pointing at the local main domain, so the network still boots, but the rows in
`wp_blogs` and `wp_site` come from the dump until they are replaced.

Also worth knowing:

- **New subsites are stored on https.** WordPress hardcodes `http` for a new subsite on a subdomain network, because in production a fresh subdomain has no certificate yet. Here it has one, so the `dev-multisite.php` mu-plugin corrects the stored `home` and `siteurl` as the subsite is created.
- **Themes and plugins are network-enabled.** On a network `setup-theme.sh` uses `wp theme enable --network --activate` and `wp plugin activate --network`.
- **Check the WP Migrate plan before relying on it for a network pull.** Multisite is not in every tier.
- **The subdirectory rewrites use `if (!-e $request_filename)`.** This is the rewrite set WordPress documents for nginx, and it has to run before nginx picks a location so the stripped URI reaches the PHP handler. `try_files` cannot do that: it would match an existing `.php` file and serve its source. The reasoning is in `multisite-subdirectory.conf`.

## Project theme

`create-site.sh` runs this when given a slug, but it also works on its own,
including on sites that already exist:

```sh
./setup-theme.sh my-blog eternia
```

It clones the repository at depth 1 into `src/wp-content/themes/eternia`, then:

1. Copies `.envexample` to `.env` and points `proxyUrl` at the local site URL.
2. Copies `auth.json.example` to `auth.json` with the ACF Pro license key as the username and the local site URL as the password.
3. Runs `composer install`, which installs ACF Pro and the other plugins into `wp-content/plugins/`. Skipped with a warning when no license key is configured.
4. Runs `pnpm install` and `pnpm run build`.
5. Activates ACF Pro, then the theme, then verifies that WordPress still loads and reverts to the previous theme if it does not.

ACF Pro has to come first, because the themes call `get_field()` while WordPress
loads. For the same reason activation is skipped when the Composer step did not
run, or when the theme is a child of a parent that is not installed. If a fatal
does happen, recover with:

```sh
docker compose run --rm wp-cli wp --skip-themes theme activate twentytwentyfive
```

Running the script again on the same site is safe. An existing checkout is left
alone, an existing `.env` keeps its other values and only has `proxyUrl`
refreshed, and the dependency steps run again.

Two things are worth knowing:

- **The starter theme does not build on its own.** `eternia` git-ignores `blocks/` and `block-library/`, and the gulp build needs `block-library/` to exist. A project theme has them committed and builds fine. When starting a new project from the starter, create those directories and remove the two lines from the theme's `.gitignore`, as the comment there says.
- **pnpm needs the dependency build scripts approved.** pnpm 10 and newer refuse to run them until they are allowlisted, and fail the whole install when any are pending, which the themes hit through esbuild and the image optimisers. The script detects that, runs `pnpm approve-builds --all` and retries. On the first install pnpm may also migrate the theme's `pnpm-workspace.yaml` to its newer `allowBuilds` format, which shows up as a change in the theme repository.

For day to day work, the watch task lives in the theme:

```sh
cd my-blog/src/wp-content/themes/eternia && pnpm run dev
```

## Site environment variables

`create-site.sh` writes a `.env` into the project directory, next to
`docker-compose.yaml`. Everything in it is passed to the `wordpress`, `wp-setup`
and `wp-cli` containers, so a theme or plugin can read it with `getenv()`:

```sh
# my-blog/.env
SOME_API_KEY=xxxx
```

A container keeps the environment it was created with, so after editing the file:

```sh
docker compose up -d --force-recreate wordpress
```

The file sits outside `src/`, so nginx never serves it, and every project
directory is git-ignored. `create-site.sh` creates it once and never rewrites it,
and the compose file wins over it, so a stray `WORDPRESS_DB_HOST` in it cannot
take the database out from under the stack.

This is not the theme's own `.env`, which configures the asset build, see
[Project theme](#project-theme). Some themes also ship a `.env` for PHP and load
it themselves with `vlucas/phpdotenv`; those keep working as they are. A theme
that calls `getenv()` without loading anything needs its values here instead.

## Pulling from a server

`pull-site.sh` copies a site's database and plugins from a server that has SSH
access and WP-CLI, such as production or staging. Run it from the project
directory:

```sh
cd my-blog
../pull-site.sh --host example.com --user deploy --port 12345 --path /data/wordpress
```

`--path` is any directory where WP-CLI finds the site on the server. `--user`
and `--port` can be left out when `~/.ssh/config` sets them. The values are saved to `remote.conf`, so after the first run `../pull-site.sh` is
enough. It asks once before it starts, unless given `--yes`, and then:

1. Streams `wp db export` from the server over SSH, gzipped, so the dump is
   never written to the server's disk.
2. Dumps the local database to `backups/<time>-local.sql.gz`, keeps the remote
   dump next to it, drops the local database and imports the remote one.
3. Sets `WORDPRESS_TABLE_PREFIX` in `.env` and recreates the `wordpress`
   container when the server uses a different table prefix.
4. Replaces the server's host name, read from its `home` option, with the local
   domain, and `http://` with `https://` for it. `--no-replace` skips this.
5. Sets the `admin` user's password to `password`, creating the user if the
   server has none.
6. Makes `src/wp-content/plugins` identical to the server's plugins directory
   with `rsync --delete`. Plugins that exist only locally are removed, except
   WP Migrate DB Pro.

`--no-db` and `--no-plugins` run only one half. The dumps in `backups/` contain
the server's personal data, so delete them when they are no longer needed.

## Daily use

All commands are run from the project directory.

```sh
docker compose up -d                          # start
docker compose down                           # stop
docker compose logs -f                        # all logs
docker compose logs -f wp-setup               # installation progress
docker compose run --rm wp-cli wp plugin list # any WP-CLI command
```

WP-CLI is not a resident container. `docker compose run --rm wp-cli wp <command>`
starts it on demand, waits for the database, and removes the container afterwards.

### Removing a site

```sh
./delete-site.sh my-blog
```

This stops the containers, deletes the database volume, removes the certificate
and its Traefik entry, then asks separately before deleting the project directory
and the `/etc/hosts` line. It lists any git repositories under `src/` with their
uncommitted and unpushed counts first, so nothing unsaved disappears by accident.

## Configuration notes

- **Where a change belongs.** Anything that should hold for every site goes in `traefik/templates/`, and `./create-site.sh --update --all` carries it to the sites that already exist. Anything true of one site goes in that site's `site.conf`. A file edited directly in a project is overwritten by the next update, which is what the confirmation before writing is for.
- **PHP and WordPress version.** Pinned in `traefik/templates/wp-template.yaml` (`wordpress:7.1.5-php8.4-fpm`, `wordpress:cli-php8.4`). Change the PHP part there to match the target hosting. The WordPress part sets the core a new site starts with: the image copies it into an empty `src/` once, and from then on core lives in `src/` and is pinned per project by the bind mount. Update an existing site with `docker compose run --rm wp-cli wp core update`.
- **Database.** MariaDB 11.8, pinned in the same template. It is the engine the WP-CLI image can talk to: against MySQL 8.0 its MariaDB client rejects the server's self-signed certificate and cannot load `caching_sha2_password`, which breaks every `wp db` command. WordPress connects as the `wordpress` user, the same as in production. The `root` account still exists: `docker compose exec mysql mariadb -uroot -prootpassword wordpress`.
- **Site URL.** `WP_HOME` and `WP_SITEURL` are defined in the compose file, so a single site stays on its local domain even right after a production database import. `wp search-replace` is still needed for URLs inside post content. A network does not get them, see [Multisite](#multisite).
- **PHP limits.** 128M uploads, 512M memory and 300s execution time for web requests; 1024M and no time limit for WP-CLI. Edit the templates and run `--update`, or edit `php/php-fpm-dev.ini` and `php/php-cli-dev.ini` in the project for a change that only holds until the next update.
- **Uploads fallback.** With a production domain configured, a request for an upload that does not exist locally is redirected to production, so a database import does not need the media library. The rule lives in `nginx/configs/uploads-proxy.conf`. The browser checks the redirect target against the page's Content Security Policy, so the `dev-csp.php` mu-plugin adds the production origin to `img-src` and `media-src` in any policy sent through the `wp_headers` filter. A theme that sends its policy with `header()` directly is not covered.
- **Outbound connections.** Everything the `wordpress`, `wp-setup` and `wp-cli` containers send out goes through `egress-proxy`, see [Outbound connections](#outbound-connections).
- **Restart policy.** Containers use `restart: "no"`, so nothing comes back after a reboot. Start the projects you are working on with `docker compose up -d`.

## Outbound connections

A VPN client takes the machine's default route for itself, and the Docker bridge
networks are then a dead end: a container still reaches the host and the LAN, but
nothing beyond them. WP Migrate cannot activate its license, `wp plugin install`
times out and Composer cannot reach packagist, while the same requests from a
terminal on the host work.

`egress-proxy`, part of the shared stack, is the way around it. It is a Squid
forward proxy that shares the host's network namespace, which is the one path out
that the VPN does route, and the `wordpress`, `wp-setup` and `wp-cli` containers
are pointed at it with `http_proxy` and the matching `WP_PROXY_*` constants. It
listens on the `docker0` gateway only, so nothing outside the machine can use it,
and it caches nothing.

Requests leave the machine exactly as they would from the host, over the VPN when
the VPN is up, so this is a detour around Docker's routing rather than around the
tunnel.

To watch what goes through it:

```sh
docker exec egress-proxy tail -f /var/log/squid/access.log
```

A machine that never runs the proxy can send traffic straight out by putting an
empty `DEV_PROXY_URL=` in the project's `.env` and recreating the containers.

## Troubleshooting

- **Browser warns about the certificate.** Run `mkcert -install`, then restart the browser. If the certificate was issued before the CA was installed, delete the site and create it again.
- **Traefik serves its own default certificate.** The site is missing from `traefik/dynamic_conf.yaml`. Traefik watches the file, so adding the entry is enough, no restart needed.
- **404 from Traefik.** The site containers are not running, or the domain is missing from `/etc/hosts`. On a subdomain network every subsite needs its own line.
- **502 from nginx.** The `wordpress` container is not up yet. Check `docker compose logs wordpress`.
- **Setup container failed.** `docker compose logs wp-setup`. It waits up to two minutes for core files and `wp-config.php`, then gives up.
- **`docker compose` complains that the env file is missing.** An older Compose does not understand `required: false` on an `env_file` entry. Create an empty `.env` in the project directory, or upgrade Compose.
- **A container reaches nothing outside the machine.** WP Migrate will not activate, `wp plugin install` hangs, Composer cannot reach packagist, and cURL error 7 fills `debug.log`. Check that the egress proxy is up with `docker ps --filter name=egress-proxy`, and start it with `cd traefik && docker compose up -d`. A site scaffolded before the proxy existed does not know about it yet: run `./create-site.sh --update <site>` for it, which rewrites `docker-compose.yaml` and leaves the database and `src/` alone. See [Outbound connections](#outbound-connections).
- **A WP Migrate pull fails with "Unable to overwrite destination file".** The plugin directory it names is not writable by `www-data`. Composer extracts dist archives with the modes stored in the archive, so plugins installed straight from wpackagist land without group write. `setup-theme.sh` fixes this, but a `composer install` run by hand reintroduces it. Repair with:

  ```sh
  cd <project>/src/wp-content
  find . -user "$(id -u)" -type d -exec chmod g+rwxs {} +
  find . -user "$(id -u)" -type f -exec chmod g+rw {} +
  ```
- **The asset build failed.** Expected for the `eternia` starter until `blocks/` and `block-library/` exist. Otherwise run `pnpm run build` in the theme directory to see the real error. The site keeps working, the theme just has no compiled assets.
- **`composer install` fails with a 401 on connect.advancedcustomfields.com.** The ACF Pro license key in `traefik/templates/licenses.env` is missing or wrong, or the theme's `auth.json` password does not match the site URL the license is registered against.
