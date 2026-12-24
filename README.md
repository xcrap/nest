# Nest

Nest is a native macOS SwiftUI app for managing local PHP development sites with FrankenPHP and MariaDB.

## What It Does

- Manage command-based projects, Cloudflare tunnel routes, and DNS records

- Manage website records with `.test` domains
- Start/stop FrankenPHP and MariaDB via Homebrew services
- Generate and reload FrankenPHP/Caddy config automatically
- Inspect the generated Caddyfile and edit overrides, security.conf, php.ini and MariaDB configuration
- Keep the first and the previous version of every configuration file Nest changes, in a `.nest-backups` folder (`/opt/homebrew/.nest-backups` for the Caddyfile)
- View FrankenPHP, cloudflared and MariaDB logs, without routine certificate messages
- HTTPS with `.test` domains via Caddy's local CA
- Optional HTTPS `.test` domain per project (e.g. `https://app.test`), reverse-proxied by Caddy to the project's dev server
- Optional `nestctl` CLI for automation (`start`, `stop`, `reload`, `render`, `doctor`, `explain`, `preview-cloudflare`, `push-cloudflare`). The CLI uses the installed `Nest.app` data by default. Pass `--dev` to manage the development build.

## Prerequisites

Install the runtimes and DNS resolver via Homebrew:

```bash
brew install dunglas/frankenphp/frankenphp
brew install mariadb
brew install dnsmasq
```

Configure dnsmasq for `.test` domains. This replaces `dnsmasq.conf`; it keeps a dated copy first, so put any settings of your own back afterwards:

```bash
{ [ ! -e /opt/homebrew/etc/dnsmasq.conf ] || cp -p /opt/homebrew/etc/dnsmasq.conf "/opt/homebrew/etc/dnsmasq.conf.nest-backup-$(date +%Y%m%d-%H%M%S)"; } &&
  printf 'port=5354\naddress=/.test/127.0.0.1\nlisten-address=127.0.0.1\n' > /opt/homebrew/etc/dnsmasq.conf
brew services start dnsmasq
```

Set up the macOS DNS resolver (requires sudo):

```bash
sudo mkdir -p /etc/resolver
sudo bash -c 'printf "nameserver 127.0.0.1\nport 5354\n" > /etc/resolver/test'
```

Set up PF port redirect (so `.test` domains work on ports 80/443):

- **Packaged app (DMG install):** open **Environment** → Port Redirect row → click **Install Helper**, then approve in System Settings → General → Login Items & Extensions. Ports 80/443 will redirect to 8080/8443 automatically on every boot — no terminal required.
- **Developing from source (`make dev`):** the blessed helper needs Developer ID signing, so dev builds fall back to a manual one-time setup:

  ```bash
  sudo bash -c 'printf "rdr pass on lo0 inet proto tcp from any to any port 80 -> 127.0.0.1 port 8080\nrdr pass on lo0 inet proto tcp from any to any port 443 -> 127.0.0.1 port 8443\n" > /etc/pf.anchors/dev.nest.app'
  ```

  Add these lines to `/etc/pf.conf`, directly above the line `rdr-anchor "com.apple/*"` (`pfctl` rejects the file if they come before `scrub-anchor` or after the filter anchors):

  ```
  rdr-anchor "dev.nest.app"
  load anchor "dev.nest.app" from "/etc/pf.anchors/dev.nest.app"
  ```

  Then reload and turn PF on: `sudo pfctl -ef /etc/pf.conf`

Trust the local CA certificate (after starting FrankenPHP once):

```bash
brew services start frankenphp
sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain /opt/homebrew/var/lib/caddy/pki/authorities/local/root.crt
```

The app's **Environment** screen verifies all prerequisites with copy-pasteable fix commands.

## Getting Started

1. Complete the prerequisites above.
2. Open `Nest.app` (or `make dev` for development).
3. Go to **Settings → Paths** and click **Auto-Detect** (or configure paths manually), then **Save**. Auto-Detect keeps paths of your own that work.
4. Add sites in the **Sites** screen.
5. Start FrankenPHP and MariaDB from the sidebar controls.
6. Open `https://your-site.test`.

## Updates

Click the Nest version at the top of the sidebar to check for updates. With the sidebar hidden, choose **Nest → Check for Updates…** from the menu bar. Automatic checks are available in **Nest → Settings…**.

## App Data

Nest stores its own config under a bundle-specific app support directory:

- development app: `~/Library/Application Support/dev.nest.app/config/`
- packaged app: `~/Library/Application Support/app.nest/config/`

Nest stores site records in `sites.json`, projects in `projects.json`, public routes in `tunnels.json` and app settings in `settings.json`.

If a file is damaged, Nest keeps readable records available for inspection and tries to save a copy of the original. It blocks writes to that file and dependent configuration changes. For example, an unreadable tunnel file blocks publication but leaves Caddy available. Nest treats incomplete settings files as damaged. It removes API tokens from new settings backups and skips the backup if it cannot safely read the JSON.

Open **Settings → Environment → Storage** to see skipped record numbers and reveal the backup. For sites, projects and tunnels, **Restore from File** accepts a complete readable list. **Keep Readable Records** discards the skipped records after confirmation. Both actions require an intact backup and an unchanged original. Stop affected project jobs in **Projects** before restoring a list that removes them or changes how they launch. If the backup could not be made or settings are damaged, repair the file outside Nest and reopen the app. A failed linked rename restores the previous site data.

The one-time Mind import keeps existing project IDs when hostnames match and updates imported links accordingly. Nest disables or skips routes it cannot reproduce, including path restrictions and multiple rules for one hostname. Check **Storage** for warnings. If a Mind JSON file cannot be read, repair it and reopen Nest to retry the import.

All service config files live in their Homebrew default locations:

- `/opt/homebrew/etc/Caddyfile` — FrankenPHP/Caddy config
- `/opt/homebrew/etc/security.conf` — security headers
- `/opt/homebrew/etc/snippets/` — Caddy snippets
- `php.ini` — PHP configuration. Homebrew keeps it in a versioned folder such as `/opt/homebrew/etc/php/8.5-zts/`. If a PHP update moves it, **Settings → Config** says so and offers the file FrankenPHP now reads
- `/opt/homebrew/etc/my.cnf` — MariaDB configuration
- `/opt/homebrew/etc/dnsmasq.conf` — DNS resolver config

FrankenPHP, MariaDB, and dnsmasq all run via `brew services`.

## Repository Layout

- `Sources/NestLib/`: library target (models, services, views)
- `Sources/Nest/`: app entry point (`@main`)
- `Sources/NestPFHelper/`: privileged root daemon for PF port redirects (prod bundle only)
- `Sources/NestPFCore/`: testable `/etc/pf.conf` editing logic used by the helper
- `Sources/NestCTL/`: `nestctl` command-line helper
- `Tests/NestTests/`: test runner
- `scripts/`: Info.plist template, entitlements, PF helper launchd plist
- `.github/workflows/`: release CI

## Development

```bash
make build      # Build
make dev        # Build and open the dev app
make run        # Alias for make dev
make test       # Run tests
make package    # Package into Nest.app
dist/nestctl help
```

## Versioning

```bash
make bump VERSION_NEW=x.y.z
git push origin main
git push origin vx.y.z    # triggers GitHub release
gh run list --limit 1     # verify release workflow status
```

The release workflow refuses to run again for a version that is already live, because replacing its download breaks updates until the feed is signed again. To rebuild it anyway, start the workflow by hand with **force**.

## Notes

- All runtimes are installed and managed via Homebrew — Nest does not install anything.
- `.test` domain routing requires dnsmasq + resolver + PF rules (see Prerequisites). Packaged builds manage PF via a privileged SMAppService helper; dev builds require a one-time manual pfctl setup.
- HTTPS requires trusting Caddy's local CA certificate once.

## Daily Workflow

**Cmd+B** hides or shows the sidebar. **Cmd+1** through **Cmd+6** switch between Sites, Projects, Tunnels, DNS, Logs and Settings. Use the sun or moon beside Settings to switch appearance. Choose **Settings → Appearance → Follow System** to follow macOS again.

Press **Cmd+F** to search Sites, Projects, Tunnels or DNS, or to find text in a log or configuration file after clicking in it. Projects can be filtered by running state, Tunnels by enabled state and DNS by proxy status. Use the menu at the end of a row for more actions. The sidebar service controls show running state and let you start and stop each service. Select the warning icon for error details.

### Local routing

**Sites** supports sorting by name, domain or folder. Pinned sites stay first. Hover over the site name to see the full folder path. Wider windows also show the folder in its own column. Nest reads small local favicons from the document root and falls back to an initial without making a network request. Select a row and use **Cmd+O** for the browser, **Cmd+Shift+F** for Finder, **Cmd+Shift+T** for Terminal or **Cmd+E** to edit. The **Enabled** switch controls the generated route. It does not check the health of the application.

**Projects** manages commands with launch agents. Set a local domain such as `app` to serve `https://app.test` through Caddy. The proxy uses `127.0.0.1:<port>` for the upstream Host header and preserves the original in `X-Forwarded-Host`. Local names must be unique across projects and sites.

Use **Suggest** to find an available port. Save checks again for reserved ports, other projects and visible listeners. An edited project may reuse a port held entirely by its own job. Start rejects reserved ports and ports outside the valid range, including for older projects. A literal `PORT` assignment must agree with the saved port even when other variables use shell expansions. Dynamic shell expressions can still choose a different port at runtime.

Editing the port, command or directory of a running project restarts it. If the old job fails to stop, Nest keeps the previous definition so you can retry. **Stop** also works when a job was installed but never became ready. Nest recognizes matching jobs from the development and packaged builds by project ID, directory and port. It leaves unrelated processes alone. Deletion stops matching jobs before removing the project.

Sites and Projects show the result of Caddy validation. Automatic edits skip identical output. When the output changes, or you choose **Apply** or **Retry**, Nest checks the current service state, validates the configuration including imports, and reloads Caddy if running. When stopped, Nest saves the validated configuration. Changes to Caddy settings during an apply remain pending until applied.

### Explain Route

Choose **Explain Route** from a site, project or tunnel context menu, or click the information button on a tunnel. Compare the saved owner and destination with active Caddy host rules, matching override files and line numbers, local listeners and linked public hostnames. A reference in an override may be an upstream or matcher. The report lists saved public routes. Use **Preview Sync** to compare them with Cloudflare.

```sh
nestctl explain shop.test
nestctl --dev explain app.example.com
```

### Publishing tunnels

**Tunnels** displays the service URL, effective port, owner and Host header used for ingress. Linked projects follow port changes. A **Manual** origin stays independent even if a project has the same hostname. Deleting a site or project disables and disconnects its linked routes. Previous public routes can remain live until sync succeeds. If `sites.json` or `projects.json` is missing when Nest opens, linked routes stay as they are so you can put the file back.

If cloudflared already has a config file that Nest did not write, Nest lists its hostnames and asks before replacing it. A copy stays in `.nest-backups`. After you stop the tunnel, saving routes does not start it again.

1. Choose **Preview Sync** in Tunnels or Settings → Cloudflare to compare saved routes with the remote tunnel. Preview reads the current rules without starting the connector or changing DNS.
2. Check additions, destination changes, removals, rule order and the default response. **Import** saves supported remote routes as manual origins and opens a fresh comparison. Rules that Nest cannot reproduce are flagged.
3. Review any remaining changes before publishing. **Cancel** leaves local edits and imports saved. **Sync Now** retries pending or failed changes. Opening Nest alone does not publish.
4. Saved edits can sync automatically. Nest asks before replacing, removing or reordering existing rules and before the first change to an already populated tunnel in a session. A sync with matching rules leaves that first review pending. Subsequent additions can sync automatically. Without API settings, changes apply only to the local connector.

The CLI prints a preview ID. A push that would replace, reorder or remove existing rules requires the corresponding ID. Replace `PREVIEW_ID` with the value you reviewed.

```sh
nestctl preview-cloudflare
nestctl push-cloudflare --confirm PREVIEW_ID
```

For a standard `<uuid>.cfargotunnel.com` target, the UUID must match the selected tunnel ID. Nest checks the approved snapshot before DNS writes and again before updating ingress. A changed snapshot stops the update. The final read and write are separate requests, so avoid simultaneous dashboard edits. Matching rules need no replacement. Publication preserves global tunnel settings, including WARP, reuses proxied CNAME records for the selected tunnel and creates missing records. Nest reports conflicting records and leaves existing DNS records in place, including after route deletion. Manage them under **DNS**.

Opening Tunnels and successful publication check public HTTPS reachability. Use the refresh button above the list to check all enabled routes or choose **Check Reachability** for one route. If public DNS resolves a name that this Mac cannot find, **Refresh Mac DNS** requests administrator approval to flush the cache and signal `mDNSResponder`. Publication never requests that approval automatically.

**Settings → Environment** contains prerequisites and service diagnostics. **Settings → Paths** contains runtime paths. Service failures also appear in the sidebar.

## Configuration Safety

**Settings → Config** displays generated Caddyfile and cloudflared YAML as read-only. Use site/route records to change generated routing. If the Caddyfile was edited by hand, Nest keeps a copy of those edits in `.nest-backups` before writing its own and tells you where. Add custom Caddy configuration in **Overrides** (`overrides/custom.caddy`), or edit `security.conf` and `php-app`; these files are preserved during regeneration.

Editor drafts survive tab and section changes. Quit asks before discarding unsaved drafts. The editor detects external file changes, reports write failures, and offers **Recovery → Restore Previous Version**, **Restore First Backup** or **Discard & Reload**. Restoring asks before it replaces unsaved edits. Nest validates Caddy support files in an isolated directory before saving and reloading, including when the source folders are symbolic links. It checks PHP directives even when no PHP site is enabled. PHP and MariaDB configuration saves require a service restart to take effect.

Before replacing a file, Nest saves its previous contents in a `.nest-backups` directory one level above the file's parent. Backups are kept outside Caddy import globs. Nest checks the editor baseline again after validation. If applying changes fails, Nest restores the previous file unless it detects a newer edit. After a failed connector restart, Nest restores the prior launch definition and attempts to restart it only if it was previously running. If Cloudflare rejects a publication, the local configuration and any DNS records already created may remain in place. Review the error and preview again before retrying.

Cloudflare API tokens are stored in the macOS Keychain under the app's bundle-specific service and excluded from JSON settings and exports. Existing plaintext tokens migrate only after Keychain storage succeeds. Importing a token-free export preserves the existing token. Historical backups created by older Nest versions are not automatically removed and may still contain old credentials.

## Verification

`make test` covers port conflicts, route explanations, partial storage recovery, stale Cloudflare approvals, configuration rollback, rejected reload/validation, preserved overrides, editor draft/write/conflict handling, process ownership, subprocess deadlines/cancellation/output, credential migration/export, DNS creation/conflicts, queued tunnel publication, stale health results, and DNS recovery/cancellation tests. The build-and-test workflow also runs on main pushes and pull requests, with a package signature check.

For isolated debug UI verification, use `make dev DEV_ARGS="--review-data /absolute/path/to/fixture-config"`. This loads fixture JSON with an in-memory credential store and disables automatic service monitoring/network repair and update checks. It is available only in debug builds. Use disposable files for all fixture paths. Service and project controls, DNS changes and publishing are disabled in this mode. Provide `dns.json` in the fixture directory to preview DNS records.
