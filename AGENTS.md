# AGENTS.md

## Purpose

Durable maintainer/agent decisions for the `chef_client_updater_enterprise` cookbook: non-obvious
implementation choices and the "do not do X because Y" rules behind them. Not a changelog.

## Architecture

Resource-driven only — no `recipes/` or `attributes/`. Four resources (`install`, `binlinks`,
`cleanup`, `remove_omnibus`) plus `libraries/helpers.rb`. Defaults live on resource properties,
`lazy` blocks, or helpers. Do not reintroduce `node['chef_client_updater_enterprise']` as an API.

**Partials.** Chef's `use` auto-prepends an underscore, so the single file `resources/_partials.rb`
is referenced as `use 'partials'` (`use '_partials'` would look for `__partials.rb`). Every resource
opens with that line. It holds the genuinely shared properties:

- `habitat_package` — `regex`-constrained to a bare `origin/name` ident. `cleanup.rb` must still
  shell-escape it; the regex is an early, actionable error, not the security control.
- `version` — `coerce`d so any casing of `latest` normalizes to lowercase. `install.rb`,
  `binlinks.rb` and `Helpers#chef_client_hab_binary_path` all compare against that literal. Before
  the coerce they disagreed (`== 'latest'` vs `.downcase`), so `version 'Latest'` meant "pinned
  version named Latest" to one resource and "newest installed" to another. Do not remove the coerce
  or reintroduce ad-hoc `.downcase` at comparison sites.
- `windows_target_dir` — an optional drive root for a new Windows installation. Shared by every
  resource so installs, binlinks, cleanup, and scheduler paths agree.

Do not split this into more partials unless a property is actually shared by multiple resources.
`use` requires Chef >= 17.0, enforced by `chef_version '>= 17.0'` in `metadata.rb`.

**`unified_mode true`** on all four resources keeps resources declared inside `action_class` methods
converging in the right order. Do not remove it.

**`desired_state: false`** marks properties describing *how* to reach state (credentials, download
tuning, toggles), keeping them out of resource reporting and why-run: `license_key`, `download_dir`,
`download_url`, `checksum`, `download_retries`, `download_retry_delay`, `manage_binlinks`,
`update_scheduler_resources`, `preserve_omnibus`, `fstab_handling` (install); `force` (binlinks);
`remove_directories` (remove_omnibus); `windows_target_dir` (shared partial). Properties describing *what* the system should look like keep
the default `true`: `product_name`, `channel`, `version`, `habitat_package`,
`legacy_omnibus_package`, `keep_versions`. `spec/unit/resources/install_spec.rb` pins the split.

## Package Identity

Two identities; mixing them breaks installs.

- **`chef-ice`** — `install`'s `product_name`. Simultaneously the Commercial Download API product
  key and the native OS package name (rpm/deb/msi). Used only by `install`.
- **`chef/chef-infra-client`** — the Habitat ident (`habitat_package`). Used by `binlinks` for
  `hab pkg binlink`, and by `cleanup` (filesystem glob under `/hab/pkgs/` to list, `hab pkg
  uninstall` to remove).

Never use `chef/chef-ice` as a Habitat ident, or `chef/chef-infra-client` as an API product key.
`remove_omnibus` touches neither — it acts on its own `legacy_omnibus_package` (default `chef`).

## Dependencies

No runtime gem dependencies and no metadata `depends` entries. Do not reintroduce `mixlib-install`
as a metadata dep, a Gemfile entry, or a vendored `files/default/*.gem` installed via `chef_gem` —
that compile-time gem install is what made every Kitchen suite non-idempotent on its first run under
a freshly installed chef-ice. Use `Policyfile.rb`; do not reintroduce Berkshelf.

## Commercial Download API

`Helpers#commercial_artifact_metadata` does one GET against
`https://chefdownload-commercial.chef.io/<channel>/<product>/metadata` and returns the only three
values needed: `url`, `sha256`, resolved `version`. See <https://docs.chef.io/download/commercial/>.

**`direct=true` is required, not cosmetic.** Without it the API returns its `/download` handler URL,
whose path carries no package extension; `install` derives package type from that path and
hard-fails on a URL it cannot derive one from. With it, the `/files/...` URL ends in the real
`.rpm`/`.deb`/`.msi` filename and the advertised sha256 matches the body byte-for-byte.

**`pv` is discarded server-side** — `DynamoServices#ProductMetadata` blanks `PlatformVersion` before
the DB lookup. Verified live: for `p=el`, omitting `pv` or sending `9`, `9.4`, `7`, `99` or
`garbage` all return the same artifact. It is still sent because the API documents it, but
`Helpers#download_api_platform_info` passes Ohai's raw `platform_version` through untouched. Do not
reintroduce derivation logic (major-version truncation, `amazon 2` → `el 7`) — it cannot change the
response. chef-ice publishes one artifact per platform-family/architecture, so there is no
compatibility fallback either.

**`pm` is deliberately not sent.** It is optional and omnitruck-service derives the package format
from `p`. A locally-guessed `pm` can only agree redundantly or disagree harmfully.

**Platform aliases exist only because the API rejects unknown names.** omnitruck-service maps `p`
via `clients/omnitruck/package_manager_mapping.go`; a missing name returns
`HTTP 400 {"message":"Unable to derive package manager for platform 'almalinux'"}`. Verified live:

- Rejected: `almalinux`, `oracle`, `oracleserver`, `scientific`, `xenserver`, `opensuse` — these are
  exactly the six entries in `DOWNLOAD_API_PLATFORM_ALIASES`.
- Accepted verbatim: `el`, `redhat`, `centos`, `rocky`, `fedora`, `amazon`, `suse`, `sles`,
  `opensuseleap`, `debian`, `ubuntu`, `linuxmint`, `windows` — passed straight through.

Keep the table minimal; remapping a name the API already accepts creates a second source of truth.
This is not hypothetical: `almalinux` is `kitchen.yml`'s RHEL proxy and `oracle` is in the Dokken
matrix. Sending `pm` explicitly does not help — the unknown name still fails the DB lookup, just
with the vaguer `{"message":"Product information not found."}` (verified with `p=almalinux&pm=rpm`).
`mac_os_x` is accepted verbatim. `spec/unit/libraries/helpers_spec.rb` pins both lists.

**`m` is `aarch64` for ARM64 and `x86_64` for x64** (`Helpers#download_api_architecture`).
On Apple Silicon Ohai reports `arm64`; the API requires `aarch64` for the DMG. Older Ohai on
Windows passes through WMI's `ARM64-based PC` `SystemType`. Normalize that too, but don't
fall back to x86_64 when a Windows ARM64 MSI isn't published. Pass Intel macOS through as
`x86_64` and let the API report unavailable artifacts instead of checking architecture locally.

**Requests go through `Chef::HTTP::Simple`**, not `Net::HTTP`, so they honor the same
`Chef::Config` proxy settings as `remote_file`. `commercial_api_get` retries transient network
errors and 5xx (`retries: 3, retry_delay: 3`); 4xx is never retried, since a bad license or unknown
version will not succeed on retry.

**The license key travels in the query string, so every error path scrubs it** via
`scrub_license_key`. `license_id` is also required on the `/files` URL itself (403 without it),
which is why the downloading `remote_file` stays `sensitive true`.

**`license_key` is typed `[String, NilClass]`, not `String`.** Its default resolves to nil when
`CHEF_LICENSE_KEY` is unset, and the `download_url` path legitimately needs no key — with a bare
`String` type, merely READING the property raised `Chef::Exceptions::ValidationFailed` and broke the
airgapped/local-mirror workflow. Callers needing a key go through `artifact_info`, which validates
before calling the Commercial Download API.

### CDN Propagation — Both `retries` and `verify` Are Required

A new release is advertised by the API before it is downloadable at every CDN edge; until it
propagates, an edge returns 403/404 or a short error body with a 200. Windows MSIs are worst
affected. `install` handles this with `retries`/`retry_delay` on the `remote_file` (tunable via
`download_retries` / `download_retry_delay`, default 5 x 30s) **plus** a `verify` block.

**`remote_file`'s `checksum` property does NOT verify a download.** It is only an idempotency
short-circuit comparing an already-present local file
(`Chef::Provider::RemoteFile::Content#current_resource_matches_target_checksum?`); nothing checks
what came off the wire. Without `verify`, a CDN error page served with a 200 goes straight to
rpm/dpkg/msiexec. Do not drop `verify` on the grounds that `checksum` is set.

Retrying is safe: `verify` runs on the staged tempfile before it is moved into place, so a rejected
body never becomes the cached artifact, and `CacheControlData.load_and_validate` discards its saved
etag/mtime when they don't match the local file, forcing a full re-download rather than a 304.

### Package Type Comes From the Download URL

`Helpers#package_extension_from_url` parses the URL actually being fetched and returns its extension
(`PACKAGE_EXTENSIONS` = rpm/deb/msi/dmg/pkg), which `install` uses to build the staging filename.
Both paths always have a full file URL: the API is queried with `direct=true`, and a user-supplied
`download_url` points at a package file.

Do not reintroduce a platform-derived extension guess — it duplicates what the URL already carries
and can silently disagree, staging an `.msi` as `chef-ice-19.3.15.rpm`. `URI#path` excludes query
and fragment, so presigned/CDN URLs with `?X-Amz-...` or `?license_id=...` resolve correctly. A URL
with no known extension raises `Chef::Exceptions::ValidationFailed` naming the accepted extensions,
built from the URL with its query stripped so `license_id` never reaches the log.

## Sensitive Data

`sensitive true` is set on the `license_key` property and on the three resources that touch key
material: the artifact `remote_file`, `file[/tmp/chef_env]`, and the Windows
`windows_env['CHEF_LICENSE_KEY for chef-ice MSI install']`. `scrub_license_key` covers the remaining
path — API failures whose URLs carry `license_id`.

## Why Not `converge_if_changed` / `converge_by` / `load_current_value`

Evaluated against Chef 19.3.15 source and deliberately rejected. Do not re-propose without reading
this.

Every action works by **declaring inner Chef resources** (`rpm_package`, `execute`,
`windows_package`, `file`, `windows_path`, `ruby_block`) rather than doing filesystem/shell work
inline. That is what buys per-step idempotency reporting, why-run support, and `not_if`/`only_if`
guards for free — and it is incompatible with `converge_by`, because of an ordering asymmetry:

- `ConvergeActions#add_action` yields **immediately** unless `Chef::Config[:why_run]` is set, so a
  `converge_by` body runs inline where it appears.
- `Chef::Provider#compile_and_converge_action` `instance_eval`s the *entire* action body to collect
  declared sub-resources, and only then calls `runner.converge`.

**So any plain Ruby in an action body — including everything inside `converge_by` — runs BEFORE
every sub-resource that action declares, regardless of source order.** Mixing the two silently
inverts the intended sequence. `converge_by` is also redundant: declared sub-resources already
report their own status, so wrapping them double-reports one change.

`load_current_value` runs once when the action starts, but this cookbook's state checks
(`binlink_current?`, `hab_pkg_dirs`, `current_native_version`) must evaluate at each sub-resource's
own converge time — `install` can install a package *during* the same converge. That is exactly why
they live in `not_if`/`only_if` guards and `lazy {}` blocks.

## Install: Native Installers Own the Migration

**Supported releases are 19.4.46.1 and newer — documented only, not enforced.** Earlier releases
have installers that ignore the settings below and delete the previous version's Habitat directory,
which this cookbook used to work around with `--noscripts`, Debian stub/restore and a direct
`migrate-ice` `execute`. Those workarounds are gone; do not reintroduce them. A code-level
minimum-version gate was deliberately removed: it could not run on Linux/Windows `download_url`
with `version 'latest'` anyway, so the floor lives in the docs. The omnibus version being migrated
from does not matter.

**macOS `download_url` + `version 'latest'` still reads the version from the DMG**
(`macos_dmg_package_version`: read-only `hdiutil attach`, `pkgutil --expand`, the
`io.chef.chef-ice.core` `PackageInfo`), in a `ruby_block` after the download. This is for
idempotency, not gating: Chef's `dmg_package` `load_current_value` only checks for the `.app` or an
unversioned `pkgutil --pkg-info` receipt, so without a version it either reinstalls every converge
or never upgrades. Do not remove it on the grounds that the gate is gone.

Each platform hands the package to its native installer, whose post-install runs `migrate-ice`:

- **RHEL/SUSE** — `rpm_package` (works on dnf/yum/zypper from a local file). chef-ice's `%preun`
  acts only on a full erase, so an upgrade keeps the previous `/hab/pkgs` version.
- **Debian** — `dpkg_package`. The `.deb` no longer declares `Conflicts: chef-workstation`, so no
  `--force-conflicts`.
- **macOS** — `dmg_package` with `type 'pkg'` and `volumes_dir "Chef Infra Client <version>"`.
  The provider attaches the image itself with `hdiutil -mountpoint /Volumes/<volumes_dir>`, so the
  DMG's own volume label does not matter (it happens to match). For `pkg` it installs whichever
  `.pkg` is on the volume, so `app` needs no override. The DMG has no SLA, so no `accept_eula`.
  its own idempotency (`.app` dir or unversioned `pkgutil` receipt) cannot tell releases apart, so
  the Habitat package directory is the guard. If `download_url` uses `version 'latest'`, the
  installer first reads the version from the downloaded DMG's `PackageInfo`; it never guesses from
  the URL filename.
  The pkg is arm64-only (`hostArchitectures="arm64"`), needs macOS 14+, installs its payload to
  `/opt/hab/migration`, and its post-install runs the shared `chef-ice-post-install.sh` (same
  `/tmp/chef_env` keys as RPM/DEB). Habitat lives under `/opt/hab` (the root volume is read-only),
  `hab` at `/opt/hab/bin/hab`, binlinks in `/usr/local/bin`. Its preinstall refuses omnibus Chef
  Workstation/ChefDK (`/opt/chef-workstation`, `/opt/chefdk`) but not omnibus Chef Infra Client.
- **Windows** — `windows_package` (`installer_type :msi`, `timeout 1800`; installs take 7-13
  minutes). All chef-ice MSIs share one `UpgradeCode`, so the new MSI replaces the old one in
  Programs and Features. Its uninstall script runs only on a real uninstall
  (`REMOVE~="ALL" AND NOT UPGRADINGPRODUCTCODE`), so a major upgrade no longer deletes the old
  release before the new one is installed. MSIs built before that change still do.

**Old releases are kept until `cleanup` only because this cookbook asks for it.** On their own, the
installers and migrate-ice remove older complete releases once the new release is installed. They
skip that removal when `CHEF_SKIP_OLD_RELEASE_REMOVAL` is set. `install` always sets it (the MSI
property `=1`; `true` in `/tmp/chef_env`), so removal stays with `cleanup`, which knows the pinned
and running versions. Do not drop it.

Every package resource is guarded by `already_current` (target version present under `/hab/pkgs`)
and notifies the scheduler reconvergence resource `:delayed`.

### Installer Settings

- **Linux/macOS** — `file[/tmp/chef_env]` (`Helpers::CHEF_ENV_FILE`, root, mode 0600,
  `sensitive true`, `action :nothing`) carries `CHEF_PRESERVE_OMNIBUS`, `CHEF_SKIP_BINLINKING`,
  `CHEF_FSTAB` (not on macOS) and `CHEF_LICENSE_KEY`. It is created by a `:before` notification
  from the package resource, so it exists only when an install is about to run. The post-install
  script parses it (never sources it, allowlisted keys only) and deletes it whatever the outcome;
  the `:delayed` `:delete` is a backstop. Known gap, deferred: if the converge fails between the
  `:before` create and the installer starting, the file is left behind until the next install.
  Do not move it to `/etc/chef-ice/` or any other new directory.
- **Windows** — MSI properties: `TARGETDIR=<windows_fs_root>\` (from `windows_target_dir`, else
  `FS_ROOT`, else `SystemDrive`; `C:\` only by default), `CHEF_PRESERVE_OMNIBUS=1` and
  `CHEF_SKIP_BINLINKING=1` (declared `Secure` in `build-infra-msi.ps1`). `CHEF_LICENSE_KEY` goes
  through a Machine-scoped `windows_env` created `:before` and deleted `:delayed`.

`fstab_handling` defaults to `ignore` when `preserve_omnibus` is true: `apply` remounts a dedicated
`/opt/chef` device onto `/hab` and hard-fails where `/opt/chef` is its own mount (every Dokken
container), and moving the omnibus filesystem contradicts preserving it.

**`preserve_omnibus false` is ignored with a warning when chef-client itself runs from omnibus**
(`running_under_omnibus?`): migrate-ice's running-client guard would wait on this very process.
Removing omnibus is `remove_omnibus`'s job on a later run. Keep it a warning, not an error.

### Windows: `TARGETDIR` Must Be Pinned Explicitly

`install` always explicitly passes `TARGETDIR`, independently of `CHEF_PRESERVE_OMNIBUS`.
`windows_fs_root` resolves Machine `FS_ROOT`, then Process `FS_ROOT`, then `SystemDrive`
(fallback `C:\`), matching Habitat's root semantics rather than the location of hab.exe.
`windows_target_dir` permits selecting a drive on a new installation, but rejects conflicts with
an existing `FS_ROOT` or default system-drive package store. A non-system root is persisted as Machine `FS_ROOT` via an independently
guarded `windows_env`, so future shells and the MSI agree. All package and binlink paths derive
from that same root; `hab_env` explicitly supplies it to CLI commands. Do not restore C:-only
helpers or make just the MSI target configurable. FS_ROOT is a Habitat internal/testing override
and arbitrary packages may contain absolute paths; a custom root needs a compatible installer.

The evidence below is historical: it establishes why explicit TARGETDIR is necessary, not why
C: must be the only supported drive.

Only chef-ice **19.3.15 and newer** carry a `SetTARGETDIR = [WindowsVolume]` custom action
(sequenced in `InstallExecuteSequence` at 799, condition `NOT TARGETDIR`). Verified by exporting the
MSI tables of both releases: 19.3.14 has neither the `CustomAction` row nor the sequence entry. On
those older MSIs Windows Installer resolves `TARGETDIR` from `ROOTDRIVE` — *the fixed drive with the
most free space*, not the Windows volume. A GitHub Actions `windows-latest` runner ships C: with
~35GB free and D: with ~145GB free, so the payload lands in `D:\hab`.

Two things then break, and neither produces a useful error:

- The MSI's embedded `PostInstall.ps1` in 19.3.14 hardcodes `$bin = 'C:\hab\migration\bin'` (19.3.15
  changed this to `Join-Path $PSScriptRoot 'bin'`). With `$ErrorActionPreference = 'Stop'`, the
  missing `migrate-ice.exe` throws, `WixQuietExec` fails, and msiexec returns a bare **1603** after
  ~20 seconds with no diagnostic. This is what failed the `multi-version` suite, whose Windows
  branch installs 19.3.14 first.
- `Helpers#hab_pkg_root` and `Helpers#chef_client_binlink_dir` hardcode `C:\hab` and `C:\hab\bin`, so
  even an MSI that installed cleanly elsewhere is invisible to every guard, binlink and scheduler
  path in this cookbook.

**Reproduced directly** on a clean Windows Server 2022 EC2 instance (single C: volume, no `C:\hab`)
by installing the 19.3.14 MSI with an explicit off-volume `TARGETDIR` — `msiexec /qn /i
chef-ice-19.3.14-1_x64.msi TARGETDIR=C:\alt\ /l*v` — which reproduced the CI signature exactly
(`EXIT=1603` after 21s). The verbose log shows the payload correctly staged at
`C:\alt\hab\migration\bin\migrate-ice.exe` while `RunPostInstallFresh` invoked

```text
WixQuietExec: Executing: C:\hab\migration\bin\migrate-ice apply airgap --fresh-install C:\hab\...
WixQuietExec: Start-Process : This command cannot be run due to the error:
              The system cannot find the file specified.
              At C:\alt\hab\migration\PostInstall.ps1:97 char:6
```

Re-running the same MSI on the same box with `TARGETDIR=C:\` exits 0 in 460s and populates
`C:\hab\pkgs\chef\chef-infra-client\19.3.14`. Note EC2 instances have a single volume, so `ROOTDRIVE`
resolves to C: there and the Kitchen `multi-version` suite passes on EC2 with or without this fix —
**do not conclude from a green EC2 run that the fix is unnecessary.** It is only observable where a
second fixed drive has more free space than C:, which is exactly the GitHub Actions runner.

Passing `TARGETDIR` explicitly on 19.3.15+ merely makes its own `NOT TARGETDIR` condition false,
which is harmless — the value is identical. MSI directory properties require the trailing backslash,
hence `C:\` and not `C:`.

**This was not, on its own, what made `multi-version` fail in CI.** With `TARGETDIR` pinned the
suite still returned 1603, for the unrelated `C:\hab` file-lock reason documented under
"`kitchen.proxy.yml` Must Install Omnibus in `pre_converge` AND Pin `chef_client_path`". Pinning
`TARGETDIR` remains correct and necessary — an off-volume install is genuinely broken for every path
above — but treat the two as independent failures that happen to share an exit code.

## Scheduler Reconvergence (in-place, no process handoff)

When a converge actually installs a new chef-ice version, `install` re-runs any already-declared
`chef_client_cron` / `chef_client_launchd` / `chef_client_systemd_timer` /
`chef_client_scheduled_task`, explicitly setting `chef_binary_path` to the resolved, fully-versioned
Habitat path (`Helpers#chef_client_hab_binary_path`) before re-running its declared action. The sole
purpose is to point an existing schedule at the newly-installed client. No re-exec or exit is
involved, on any platform.

**Do NOT point `chef_binary_path` at the mutable `/bin/chef-client` binlink — on Linux/macOS.**
Scheduler resources re-resolve it at every *scheduled* invocation as root/SYSTEM, so a writable
well-known symlink there is a standing local privilege-escalation target between runs. The versioned
Habitat path points at the immutable, Habitat-verified payload.

**Windows is the deliberate exception**, and `chef_client_hab_binary_path` short-circuits to
`chef_client_binlink_path` (`C:\hab\bin\chef-client.bat`) there whenever that file exists. Two
independent reasons, and both must hold:

- **The threat model does not apply.** `hab pkg binlink` does not create a symlink on Windows; it
  generates a `.bat` shim whose *contents* name the resolved, fully-versioned package path. The
  version is pinned inside the file rather than by the path used to reach it, so there is no mutable
  indirection to hijack. `test/integration/scheduler-fix/default_test.rb` asserts this directly —
  the shim must contain a `hab\pkgs\chef\chef-infra-client` path and the expected version — so the
  premise can never silently stop being true.
- **Disagreeing with Chef core is not idempotent.** `Chef::Resource::Helpers::PathHelpers#chef_client_hab_binary_path`
  — the `chef_binary_path` *default* for every `chef_client_*` scheduler resource — returns exactly
  that shim on Windows (`return bat_path if File.exist?(bat_path) && ChefUtils.windows?`), and only
  falls through to `File.realpath($PROGRAM_NAME)` (the versioned path) elsewhere. Returning anything
  else on Windows guarantees a permanent diff against that default: every converge that re-evaluates
  it flips the scheduled task back and reports `windows_task[chef-client] task updated`, forever.
  On Linux the two already agree, which is why only Windows needs the special case.

**The Windows short-circuit is conditional on the shim naming the version resolved for THIS
converge**, via `Helpers#windows_binlink_targets?`. That the shim pins a version is the whole
justification for pointing a schedule at it, so it has to be the *right* version: a shim left behind
by a previous install still names the old package directory, and following it would hand the next
scheduled run the exact version this converge just replaced. Chef core's own helper does not check
this — it returns the shim on sight — so the check has to live here. When the shim does not match,
the cookbook logs a warning and falls back to the versioned Habitat path: correct scheduling wins
over matching Chef's default, and the resulting `task updated` on later converges is a true signal
that the binlink is unmanaged or stale, not noise.

`windows_binlink_targets?` compares only the trailing `ORIGIN/NAME/VERSION/RELEASE` ident, because
`hab_pkg_dirs` yields forward slashes on Windows while `hab pkg binlink` writes backslashes; it
normalizes separators and requires the full four-segment ident, standing alone (no adjacent word
character, `.` or `-`), so `19.3.15` cannot match a shim naming `19.3.150`.

In practice the fallback is dormant: the reconverge `ruby_block` is driven by a `:delayed`
notification, and `Chef::Runner#converge` drains those only after every declared resource —
including `chef_client_updater_enterprise_binlinks`, declared later in `action :install` — has
already converged. So with `manage_binlinks true` the shim is always freshly rewritten before the
schedule is repointed. It fires only when `manage_binlinks false` leaves nobody maintaining the
binlink, or on the `action :install` early-return path (pinned version already installed), which
returns before `binlinks` is ever declared.

`test/integration/scheduler-fix/default_test.rb` asserts all of this on the target: that the task
command names the shim, that the shim contains `hab\pkgs\chef\chef-infra-client\<version>\<release>`
with the version *in position*, and that the two agree with each other.

`spec/unit/libraries/helpers_spec.rb` pins every branch: the Windows short-circuit when the shim
matches (including when it matches an explicitly pinned older `version`), the fallback when the shim
is stale, the fallback when no shim exists yet, that a `19.3.150` shim does not satisfy a `19.3.15`
resolution, and that Linux *never* short-circuits even when `/bin/chef-client` is present.

**Must explicitly SET the property — resetting is not enough.** An older bootstrap chef-client's
`chef_binary_path` default can be a plain hardcoded path, not a `lazy {}` block at all, so
`Property#reset` (which only forces a *default* to re-evaluate) changes nothing. Even for a lazy
default, `Property#get` only re-evaluates while the property is unset; the first read caches.

**`chef_client_hab_binary_path` takes the resource's `version`, not just `pkg`, and resolves the
PINNED version** rather than always `hab_pkg_dirs(pkg).last`. Multiple versions can coexist under
`/hab/pkgs`; a user pinning an older release (rolling back a regression) must not be silently
repointed at a newer one. `latest` resolves to `.last`; any explicit version filters to it (newest release of THAT version).

Declaration order relative to `install` does not matter — Chef compiles the whole resource
collection before converging. **Gotcha**: inside `action_class`, `run_context` is a CHILD
`RunContext` scoped to that action; only `run_context.root_run_context.resource_collection` reaches
the shared collection.

This does not risk pointing at a version `cleanup` later removes. The delayed notification is
registered in `install`'s own child `RunContext`, so `Chef::Runner#converge` drains it at the end of
`install`'s action — not the end of the whole run — so reconvergence happens before `cleanup`.

**On Windows the resolved path is forward-slashed.** `Helpers#hab_pkg_root` returns
`"C:/hab/pkgs/#{pkg}"` and `chef_client_hab_binary_path` builds on it with `File.join`, so the value
written into the scheduled task is `C:/hab/pkgs/chef/chef-infra-client/<v>/<release>/bin/
chef-client.bat`, not a backslashed path. Windows accepts either separator and nothing normalizes
them, so `test/integration/scheduler-fix/default_test.rb` matches `[\\/]` rather than asserting on
that incidental formatting — a backslash-only regex there fails against a perfectly correct task.

**Notification-bound, by design.** The `ruby_block` is `action :nothing`, driven only by delayed
notifications from resources meaning "chef-ice was actually installed or upgraded in *this*
converge". Every native package resource (`rpm_package`, `dpkg_package`, `dmg_package`,
`windows_package`) carries `notifies :reconverge, 'chef_client_updater_enterprise_scheduler_reconvergence[default]', :delayed`
and is guarded by `already_current` (the target version is present under `/hab/pkgs`), so a
steady-state converge neither installs, notifies, nor reconverges. The installers run migrate-ice
themselves (inside the msiexec transaction on Windows), so the package resource is the only
correct notifier. Without it a schedule is never repointed.

The `chef_client_updater_enterprise_scheduler_reconvergence 'default'` resource itself is declared
once, near the top of `action :install`, as `action :nothing` guarded by
`only_if { new_resource.update_scheduler_resources }` — it performs no work on its own and exists
purely as a notification target. This makes the gating exact and symmetric: reconvergence fires
if and only if BOTH (a) `update_scheduler_resources` is true (the `only_if`) AND (b) some resource
this converge notifies it `:delayed` because ITS OWN idempotency check reported a real change (an
actual install/upgrade happened). Neither condition alone is sufficient, and no code path declares
or runs it any other way.

**Without reconvergence** (`update_scheduler_resources false`), a scheduler resource declared before
chef-ice is binlinked bakes in a stale path permanently. Separately, `cleanup` only excludes the
currently-*running* ident — once a lagging pinned version is no longer running, cleanup removes it
like any other, breaking a schedule still pointing at it.

## Cleanup Uses Direct `hab pkg uninstall`, Not `habitat_package`

`cleanup` removes old Habitat versions via a plain `execute` running
`hab pkg uninstall <origin>/<name>/<version>/<release>` (full ident). Do not "simplify" to
`habitat_package` without re-verifying on a live multi-version Kitchen suite.

**The bug:** `Chef::Provider::Package::Habitat#installed_version` runs `hab pkg path <origin/name>`
with no version qualifier — Habitat's *current/active* package, not "does this version exist on
disk". With multiple versions present it can report an older, still-installed version as "not
installed", so `habitat_package action :remove` silently no-ops.

**The fix:** drive `hab pkg uninstall` against the full ident, bypassing that idempotency check.
Each `execute` is uniquely named per ident and guarded with `only_if { File.directory?(...) }`
against that version's actual package directory. `HAB_LICENSE=accept-no-persist` is supplied via
`environment` to avoid an interactive prompt. The ident backing the currently-running chef-client is
excluded from `to_remove` before any `execute` is declared (`running_hab_ident`).

Both `hab_binary` and `ident` are `Shellwords#shellescape`d before interpolation — keep this even
though `habitat_package` is regex-validated. `spec/unit/resources/cleanup_spec.rb` asserts against
the declared `execute["remove Habitat package <ident>"]` resources and their `command` content, not
a package matcher.

**Dependents are skipped, not failed.** Habitat refuses `hab pkg uninstall` of a release another
installed package depends on (`Can't remove package: ... It is a dependency of N packages`); the CI
runner's Chef Workstation is built on its own `chef/chef-infra-client` release, which failed
`multi-version` on Windows and macOS. Before declaring each `execute`, `cleanup` calls
`Helpers#hab_pkg_dependents`, a pure-Ruby scan of the `DEPS` and `TDEPS` files in every other
installed package directory under the Habitat package root (same on Linux/macOS/Windows; a directory
counts only with a regular `IDENT`, as everywhere else). A release with dependents is skipped with a
`Chef::Log.warn` naming the dependents; any other uninstall failure still fails the converge. Do not
catch/ignore the `hab pkg uninstall` failure instead — that would hide real errors. The scan runs in
the action body (plain Ruby), which is correct here because it must see the filesystem at cleanup's
own converge time. `cleanup_spec.rb` and `helpers_spec.rb` cover it with temp-dir fixtures (DEPS, TDEPS
only, no dependents, dependent without `IDENT`).

## Binlinks

`hab pkg binlink` creates symlinks for all package binaries. This cookbook relies on Habitat's
platform-default destinations: `/bin` on Linux, `/usr/local/bin` on macOS, and `.bat` shims in
`C:\hab\bin` on Windows (added to system PATH via `windows_path`).

`:remove` deletes `chef_client_binlink_path` (the `chef-client` link or `.bat` shim) with a `file` resource. Habitat has no bulk unbinlink command, so other package binlinks are left alone.

`install`'s `manage_binlinks` controls both halves: when false the installer is told
`CHEF_SKIP_BINLINKING` (`--skip-binlinking` for migrate-ice) and `binlinks` is not declared; when
true the installer binlinks and `binlinks` is declared as well.

`:create`'s `execute` MUST stay idempotent on every platform: the installer's migrate-ice already
creates the binlink as a side effect when `manage_binlinks` is true, so the `not_if`
(`binlink_current?` in `resources/binlinks.rb` on Linux/macOS, `Helpers#windows_binlink_targets?` on
Windows) is satisfied immediately and `hab pkg binlink` never re-runs in practice. Linux/macOS check
via `File.symlink?`/`File.readlink`; Windows binlinks are generated `.bat` shims (never true
symlinks), so they instead check whether the shim's content already references the resolved release.
The Windows check is the same helper the scheduler path uses, so the two cannot disagree. Do not
remove either guard.

Stale-destination cleanup on Linux/macOS uses a `file` resource with `action :delete`, not a
`ruby_block` calling `::File.unlink` — `file` is idempotent and why-run aware and correctly reports
"up to date", whereas a `ruby_block` reports "updated" every time. Its guard still discriminates a
stale *regular file* (an old omnibus binary at `/bin/chef-client`) from a symlink or directory:
`file action :delete` would happily unlink a correct current symlink, and `hab pkg binlink --force`
already replaces a symlink whose target changed. Deleting a correct symlink every converge is
exactly what previously made this resource non-idempotent.

`spec/unit/resources/binlinks_spec.rb` pins the binlinks guards at the resource boundary with real
files in a temp directory (symlink, stale regular file, `.bat` shim) and a stand-in `win32/registry`
for the `windows_path` guard.

## Omnibus Removal

`remove_omnibus` removes ONLY `legacy_omnibus_package` (default `chef`) via the native package
manager. It does not touch chef-ice or the Habitat install — that is `cleanup`'s job. Keep "remove
the old thing" and "manage the new thing" separate.

**Guards.** It logs a warning and returns rather than acting when either the running chef-client is
itself executing from the legacy omnibus install (`running_under_omnibus?` — removing files a
running process executes from would break the converge), or no chef-ice Habitat package is installed
yet (`hab_pkg_dirs(habitat_package)` empty — never tear down the fallback before its replacement is
confirmed).

**Linux/macOS** use the native `package ... action :remove` (idempotent, correct up-to-date
reporting) rather than shelling out to rpm/dpkg. With `remove_directories`, both delete `/opt/chef`
only — not `/opt/chef-ice`, which does not exist; chef-ice's payload lives under `/hab/pkgs/`
(`/opt/hab/pkgs/` on macOS). macOS additionally runs `pkgutil --forget` for each omnibus receipt
that is registered and, with `remove_directories`, deletes the `/usr/local/bin` symlinks pointing
into `/opt/chef` (`Helpers#legacy_omnibus_symlinks`) — the omnibus pkg's postinstall creates them
and nothing else removes them, matching Chef's documented macOS uninstall. Links already repointed
at chef-ice are left alone.

**macOS receipt ids are not the package name** (verified with `pkgutil --pkgs` on macOS 15 arm64):
omnibus registers `com.getchef.pkg.chef` (older builds `com.chef.chef`), chef-ice registers
`io.chef.chef-ice.core`. They live in `Helpers::MACOS_PKG_RECEIPTS`; `remove_omnibus` looks up its own
ids through `macos_pkg_receipts`. Keep chef-ice's entry — `remove_omnibus` only touches omnibus ids.
`current_native_version` has no macOS branch: `install`'s macOS guard is the Habitat package directory.

An earlier concern that `dnf_package`'s bundled `dnf_helper.py` might be missing after `migrate-ice`
does not apply: removal only runs once already confirmed under chef-ice, so the loaded chef gem's
`dnf_helper.py` is always chef-ice's own copy.

**Windows** deletes `C:\opscode\chef` with `remove_directories`, and **discovers the display name
before calling `windows_package`.** Chef core matches the Programs-and-Features *display* name by
exact string equality, not `legacy_omnibus_package` (`chef` is only the Linux rpm/dpkg name) — the
omnibus MSI registers as `Chef Infra Client v<version>`, which varies per box. The
`legacy_omnibus_display_name` `action_class` method runs `Get-Package -Name 'Chef Infra Client*'`
(via `shell_out` argv-array form, avoiding shell injection), filtering out `chef-ice`/`air-gapped`
matches since chef-ice's MSI entry also starts with `Chef Infra`. Do not hardcode a name or pass
`new_resource.legacy_omnibus_package` — neither matches the registry entry.

**Mount-point edge case: `/opt/chef` may itself be a mount point — never `rmdir` it, only empty it.**
Some customers mount a dedicated block device there, and the official `chef/chef` Dokken image
declares it a Docker `VOLUME`. `directory action :delete` on a mount point is an `rmdir()`, which the
kernel unconditionally refuses with `Errno::EBUSY` even when empty — not something `only_if` or
retries can work around. `Helpers#mount_point?` detects it (comparing `File.stat(path).dev` against
the parent's) and, when true, deletes each entry underneath individually via `file`/`directory`.
Plain directories keep the single `directory action :delete` path.

## Windows PATH Repair Before `msiexec`

`install`'s Windows branch calls `Helpers#repair_windows_path!` immediately before
`windows_package`. Accounts that have never interactively logged on — CI's `net user /add` user
driven over WinRM being the canonical case — can expose a PATH that contains literal, unexpanded
`%SystemRoot%`-style tokens (inherited from the default profile template) or omits the Windows
system directories entirely. `Mixlib::ShellOut` does a literal directory search with no `%`
expansion, so both break every bare-name OS executable and the MSI dies with `'msiexec' is not
recognized...` even though it is present on disk (this failed EVERY Windows suite). The helper does
both: expands `%VAR%` tokens AND appends any missing System32/Windows/Wbem/WindowsPowerShell
directories (case-insensitively deduplicated). Expansion alone is insufficient — it can only repair
entries that are already present.

## Chef Core Idempotency-Reporting Bugs (Windows)

- **`windows_env` has no built-in idempotency** — create and delete both act unconditionally every
  converge. The transient `CHEF_LICENSE_KEY` pair in `install` is therefore declared
  `action :nothing` and driven **only** by notifications from the `windows_package`:
  `notifies :create, ..., :before` and `notifies :delete, ...(cleanup)', :delayed`.

  **Do not go back to a `not_if` guard comparing versions.** The previous implementation used
  `not_if { pkg_version && current_native_version(product_name) == pkg_version }`, i.e. a
  PowerShell scrape of the registry `Uninstall\*` keys (`DisplayName -like '*chef-ice*'`,
  `-ExpandProperty DisplayVersion`) compared against the version the Download API advertised. That
  is a *second, independently-derived* answer to a question `windows_package` already answers via
  MSI `ProductCode` + `MsiGetProductInfo`. Whenever the two disagreed the pair reported 2 updated
  resources on every converge forever — which is exactly what failed the `default`,
  `preserve-omnibus` and `scheduler-fix` Windows suites (`3/16`, `3/11`, `5/14` resources updated on
  the second converge) even while Chef itself correctly logged
  `windows_package[chef-ice] action install (up to date)`.

  The `:before` notification makes the decision *exact* rather than merely better: `Chef::Runner`
  `#run_action` runs the notifying resource in `forced_why_run` first and fires before-notifications
  only when that pass sets `updated_by_last_action?`, then resets the flag before the real action.
  Under why-run `ConvergeActions#add_action` skips the block but still marks the resource updated, so
  nothing installs twice. Verified end-to-end with a scratch `unified_mode true` cookbook: a
  no-change third converge reports `0/N resources updated` with neither notification firing.

  Both notifications use **string** resource references and both work under `unified_mode`. The
  `:before` target must be declared *before* the notifying resource (`RunContext#notifies_before`
  raises `UnifiedModeBeforeSubscriptionEarlierResource` otherwise); the `:delayed` cleanup target is
  deliberately declared *after* it, and is drained by `Chef::Runner#converge` at the end of
  `install`'s child `RunContext`. `:immediately` is not used — `RunContext#notifies_immediately` has
  a unified-mode path that silently downgrades a string reference to "delayed until declaration".

  Any future one-shot `windows_env` bracketing an idempotent operation should use this same
  notification pattern rather than a hand-rolled guard.
- **`windows_task` is not idempotent unless `start_time` (and `start_day`) are pinned** —
  `Chef::Provider::WindowsTask#set_start_day_and_time` assigns `new_resource.start_time =
  Time.now.strftime('%H:%M')` and `start_day = Time.now.strftime('%m/%d/%Y')` whenever the caller
  left them nil, and `start_time_updated?` / `start_day_updated?` are guarded on those same
  properties being truthy. So an unpinned task compares "now" against whatever was stored on the
  first converge and reports `task updated` as soon as the clock crosses a minute (or midnight)
  boundary. `chef_client_scheduled_task` leaves both nil by default and forwards them straight
  through, which is why `test/cookbooks/.../recipes/scheduler_fix.rb` pins `start_time '00:00'` and
  `start_date '01/01/2026'`. `test/integration/scheduler-fix/default_test.rb` only asserts on the
  task's *command*, so pinning the schedule does not weaken it. This was necessary but not
  sufficient on Windows until `chef_client_hab_binary_path` was aligned with Chef core's own
  `chef_binary_path` default — see "Scheduler Reconvergence" for that second, independent cause.
- **`windows_path :add` never propagates its inner `env` sub-resource's "no change" status** — the
  outer resource counts as updated even when the nested `env "path"` is up to date.
  `binlinks.rb`'s `windows_path 'C:\hab\bin'` works around this with an explicit `not_if` reading
  the live Machine PATH (`Helpers#windows_machine_env('path')`, falling back to `ENV['PATH']`), matched
  case-insensitively. `windows_machine_env` is the one registry reader, shared with `windows_machine_fs_root`.

**General pattern**: treat any Chef-core resource with internally-nested sub-resources as suspect on
converge-twice checks, and guard it independently with `not_if`/`only_if`.

## Unit Testing (ChefSpec/RSpec)

`spec/unit/` runs via `chef exec rspec` (Chef Workstation bundles ChefSpec/RSpec — no Gemfile).

With no `recipes/` directory ChefSpec never registers the custom resources on its own (Chef only
compiles library/resource files for cookbooks in the run_list). `spec/spec_helper.rb`'s
`converge_resource` converges a throwaway `spec/fixtures/cookbooks/chefspec_shim` cookbook that
`depends` on this one, and defaults `step_into` to all four custom resources so `action_class` code
actually executes.

The real parent directory can't be ChefSpec's `cookbook_path` if another checkout declaring the same
cookbook name is ever present alongside it — Chef's `CookbookLoader` refuses duplicate names.
Instead `spec/fixtures/cookbooks/chef_client_updater_enterprise/` holds **per-file** symlinks back
to the real `metadata.rb`/`resources`/`libraries`. Do not replace these with directory-level
symlinks — `Dir.glob` does not recurse into symlinked directories, only symlinked files. **Whenever
a resource/library file is added, removed, or renamed, update the matching symlink**;
`spec/unit/fixture_sync_spec.rb` fails if the sets drift.

`.rubocop.yml` lints everything including `spec/` and `test/`; only `Gemfile` and `Policyfile.rb`
are excluded. Lint with `cookstyle` (not rubocop-chef).

`.rspec` sets `--pattern spec/unit/**/*_spec.rb`, which overrides file arguments: `rspec <file>`
still runs the whole suite. Filter with `-e` or `file:line` instead.

Fauxhai ships no `mac_os_x` 15 data, so macOS specs use `12`. They also stub `hab_pkg_dirs`,
because the macOS Habitat root `/opt/hab/pkgs` is real on a Mac running Habitat-based Chef
Workstation and would otherwise leak into the specs.

ChefSpec's `find_resource` evaluates lazy properties of every resource it scans; asserting a
resource is absent by name (`resource_collection.all_resources.map(&:to_s)`) avoids tripping the
binlinks `execute`'s lazy command, which raises when no Habitat package is installed.

Chef Workstation 26.1.3 (Habitat-based) bundles ChefSpec 9.3.6, which requires
`rspec/matchers/expecteds_for_multiple_diffs`, a path its bundled rspec-expectations 3.13.5 does not
provide (the class lives in `multi_matcher_diff.rb`). Locally this needs an out-of-repo `-I` shim
file that requires `rspec/matchers/multi_matcher_diff`; also unset `GEM_HOME`/`GEM_PATH` so chruby
gems don't shadow Workstation's. Do not add the shim to the repo.

## Test Kitchen Platforms and Suites

Six suites, each backed by a run-list in
`test/cookbooks/chef_client_updater_enterprise_test/recipes/`: `default`, `preserve-omnibus`,
`remove-omnibus`, `multi-version`, `scheduler-fix`, `scheduler-reconvergence`.

**`multi-version`'s expected version is resolved at verify time, not pinned.** Its second install is
deliberately unpinned (`version 'latest'`), so `test/integration/multi-version/default_test.rb`
GETs `/stable/chef-ice/versions/latest` from the Commercial Download API and asserts the single
retained Habitat version equals it. `/versions/latest` is used rather than `/metadata` because it
takes no platform parameters — the InSpec runner's OS is irrelevant and no platform alias is needed.
The call runs on the runner (not the target) using `ENV['CHEF_LICENSE_KEY']`, never an InSpec input,
so the key stays out of input/log output; any failure returns nil and degrades to a visible `skip`
rather than a spurious failure. An explicit `expected_chef_ice_version` input still wins, for
airgapped runs. `kitchen.yml` shares the pinned baseline between the recipe and verifier.

**The baseline is the Habitat package `chef/chef-infra-client/19.4.46`, installed by the CI workflow
before Kitchen runs.** The Commercial Download API resolves `v=19.4.46` to 19.4.46.1 on every
platform (no separate 19.4.46 package exists), but Habitat Builder holds the real 19.4.46 in
`stable` (also `current`/`unstable`) for x86_64-linux (`20261016171510`), aarch64-linux
(`20261016172003`), x86_64-windows (`20261016182430`) and aarch64-darwin (`20261016175143`). Every
`chef/*` Habitat package, and even `chef/hab` through the official install script, returns 401
without a Builder token, so the repository secret `HAB_AUTH_TOKEN` is required. This tests a
**Habitat release transition, not a native package-to-package upgrade**: the baseline never went
through a native installer, and 19.4.46.1's native installer finds an existing Habitat client and
keeps it side by side.

Token rules (do not relax): `HAB_AUTH_TOKEN` is set only through a step-level `env:` on the steps
that fetch Habitat packages. It never appears in `run:` text, `set -x` output, Kitchen config or
attributes, test recipes, the Dokken container, artifacts, or the converge target's environment;
`sudo` gets it through `--preserve-env=HAB_AUTH_TOKEN,HAB_LICENSE`, never `-E`. The test recipe does
not install the baseline and never receives the token; it only fails when the baseline is missing
from the disk BEFORE the 19.4.46.1 install (the marker block runs first). When the secret is empty
(fork pull requests) the steps print a `::notice::`, unset the variable and try anonymously.

Per target:

- **Dokken (Linux containers):** the runner installs the Habitat CLI, `hab pkg download`s the
  baseline into a directory, and copies the artifacts and a static `hab` into the container, where
  `hab pkg install --offline --ignore-install-hook <exact ident>` installs it. The package's install
  hook fetches `core/busybox-static` from Builder, which would need the token in the container, and
  `--offline` still resolves a fuzzy ident over the network, hence the exact ident and the skipped hook.
  The borrowed `hab` is removed afterwards. Nothing depends on the baseline, so cleanup removes it.
- **Ubuntu real runner:** `hab pkg install` runs on the runner. Cleanup removes the baseline.
- **macOS and Windows:** the runner's Chef Workstation (Habitat `chef/chef-workstation` 26.2.0) already
  depends on `chef/chef-infra-client/19.4.46/<same release as the stable baseline>`, so the
  workflow's `hab pkg install` reports `0 new packages` and cleanup must SKIP it with the dependents
  warning. The verifier pins this per platform (`expected_baseline_kept`, default true on
  macOS/Windows and false on Linux) in addition to deriving it from `DEPS`/`TDEPS`; do not weaken
  either. The Windows second-run idempotency step still skips `multi-version`.

The recipe writes a marker (`/tmp/chef-ice-multi-version-releases.txt`, `C:/chef-ice-multi-version-releases.txt`)
listing the release idents on disk after step 1. The verifier asserts the marker exists, names the
baseline version (on every platform), then for each recorded older release derives from `DEPS`/`TDEPS`
whether it must be gone (no dependents) or still present (another package depends on it, so cleanup
skipped it), and that the retained set equals the newest release plus those skipped ones. Do not
weaken this to a version-count check: it passes vacuously when the baseline was never installed.
Do not reintroduce a hardcoded `expected_chef_ice_version` for this suite — without
the API check, a silently no-opping `install latest` still leaves exactly one version behind with a
correct binlink and passes every other control in the profile (verified by mutation test).

`metadata.rb` declares broad OS-family `supports`, but tested platforms are narrower and differ per
driver. There are **four** kitchen config files; `kitchen.yml` is the base and the others are
selected with `KITCHEN_LOCAL_YAML`:

- `kitchen.yml` (Vagrant, default) — AlmaLinux 9/10, openSUSE Leap 15/16, Ubuntu 24.04/26.04,
  Windows Server 2022, Windows 11.
- `kitchen.dokken.yml` — the broad Linux matrix (18 platforms: Amazon Linux 2023, AlmaLinux 8/9/10,
  Debian 12/13, Fedora latest, openSUSE Leap 15/16, Oracle Linux 8/9/10, Rocky Linux 8/9/10, Ubuntu
  22.04/24.04/26.04). No Windows.
- `kitchen.ec2.yml` — RHEL 9/10, openSUSE Leap 16, Ubuntu 24.04/26.04, Windows 11, Windows Server
  2022/2025. Substitutes RHEL for Vagrant's AlmaLinux proxies.
- `kitchen.proxy.yml` — `localhost`, `macos-latest`, `windows-latest`, and `windows-11-arm`, used
  by the Ubuntu, macOS, and Windows CI jobs. The Windows matrix excludes `windows-11-arm` until
  stable native ARM64 packages exist for chef-ice, Chef Workstation, and omnibus Chef 18.

Only `suites:` and `provisioner:` are inherited from `kitchen.yml` via Test Kitchen's recursive
merge; `platforms:` are matched by name and replaced wholesale, so a suite runs against whatever the
active file declares. `Kitchen::Instance.name_for` strips dots, so platform `ubuntu-24.04` yields
instance `ubuntu-2404` — which is why CI matrices name `ubuntu-2404` while the YAML says
`ubuntu-24.04`.

**Consequence: any platform-name list inside `kitchen.yml` must cover the union of every file's
names**, because lifecycle hooks live in `kitchen.yml` but run under whichever driver is active.

### `kitchen.proxy.yml` Must Install Omnibus in `pre_converge` AND Pin `chef_client_path`

The `proxy` driver's target IS the GitHub Actions runner, which already has
chef-workstation-enterprise installed under `C:\hab`. Unlike the Vagrant and EC2 drivers — whose
boxes are bare and therefore always get omnibus Chef 18 at `C:\opscode\chef` — the provisioner's
default `install_strategy: once` detects that Habitat chef-client (`chef installation detected at
C:\hab\pkgs\chef\chef-infra-client\...`) and **skips its own omnibus bootstrap**. Two suites broke
on that one difference, and both were misdiagnosed as MSI bugs before the Windows Installer log was
captured:

- **`multi-version` returned 1603 in ~10s.** The converging chef-client was itself executing out of
  `C:\hab`, holding `C:\hab\pkgs\core\zlib\1.3.1\...\bin\zlibwapi.dll` open. `migrate-ice` unpacks
  the chef-ice bundle *into* `C:\hab` and hit that file: `failed to create file ... zlibwapi.dll:
  The process cannot access the file because it is being used by another process`, then rolled back.
  This is the Windows analogue of `running_under_omnibus?` — you cannot replace files the running
  chef-client is executing from.
- **`preserve-omnibus` failed its `C:\opscode\chef` assertion**, because no omnibus install was ever
  created. `remove-omnibus` was passing *vacuously* for the same reason.

The fix is **two settings that are only correct together**; either alone leaves the runner converging
out of `C:\hab`.

1. **A `pre_converge` lifecycle hook installs omnibus Chef 18** via the Commercial Download API,
   guarded by `Test-Path 'C:\opscode\chef\bin\chef-client.bat'` so it is idempotent.
   `Kitchen::Instance#transition_to` wraps `run_with_hooks(transition) { send("#{transition}_action") }`,
   so `pre_converge` completes entirely before `converge_action` — including before the provisioner's
   own install/bootstrap step. Platform-level `lifecycle:` blocks **merge** with suite-level ones
   (`kitchen diagnose` confirms `remove-omnibus` carries both this `pre_converge` and its own
   `post_converge`).
2. **`provisioner.chef_client_path` is pinned** to `C:\opscode\chef\bin\chef-client.bat`, because
   installing omnibus is *not by itself sufficient*.
   `Kitchen::Provisioner::ChefInfra#find_chef_executable` searches, in order:
   1. `config[:chef_client_path]`
   2. `C:\hab\chef\bin\chef-client.ps1`
   3. `C:\hab\pkgs\chef\chef-infra-client\*\*\bin\chef-client.bat`
   4. `C:\opscode\chef\bin\chef-client.bat`

   **Step 3 precedes step 4**, so with `C:\hab` populated an omnibus install can only win via step 1.
   And `chef_client_path`'s own default interpolates `chef_omnibus_root`, which is assigned only as a
   *side effect* of install-command generation (`config[:chef_omnibus_root] = installer.root`); until
   that runs the default collapses to the useless `"\bin\chef-client.bat"` (confirmed via `kitchen
   diagnose`). So it must be set explicitly.

Do not "simplify" this back to `install_strategy: always`. That reinstalls omnibus on every converge
(slow, and it re-creates `C:\opscode\chef` after `remove-omnibus` deletes it) while still losing the
executable-resolution race at step 3 unless `chef_client_path` is pinned anyway. There is no
"install omnibus even though some other chef exists" setting — `once` looks for *any* chef-client.

Corollary: a 1603 from the chef-ice MSI is **not** self-diagnosing. `msiexec /qn` yields an empty
STDOUT/STDERR, so the Chef log shows only `returned 1603`. The Windows CI job enables the Windows
Installer logging policy and prints the resulting log on failure; leave that in place. Two plausible
causes (a wrong `TARGETDIR`, and a pre-existing Habitat `chef-infra-client` of a different version)
were both disproven against live EC2 boxes before the log identified the real one.

### Remote Shells Inherit No Environment

`kitchen exec` and lifecycle `remote:` commands open a **fresh WinRM/SSH shell that inherits nothing**
from the Kitchen host — `Kitchen::LifecycleHook::Remote#run` goes straight to
`instance.transport.connection(...)`. Without `HAB_LICENSE` in scope, chef-client stops at an
interactive `Do you accept the 1 product license? [yes/No/quit]` prompt for **Habitat** and exits 1.
Every such command therefore sets its licence/kitchen vars inline (`$env:X='...'; ` for PowerShell,
`export X=...; ` for sh). The Linux/Dokken path never hit this because it passes them via
`docker exec -e`.

Relatedly, **`kitchen.proxy.yml` repeats the WinRM credentials under an explicit `transport:` block.**
`Kitchen::Driver::SSHBase#backcompat_merged_state` injects driver credentials on the converge/verify
path only; `LifecycleHook::Remote#run` calls `instance.transport.connection(state_file.read)`
directly with no merge, so a hook fails with `password is a required option` if the credentials live
only under `driver:`.

Do not add a platform without confirming the Commercial Download API publishes chef-ice artifacts
for it (`GET /<channel>/chef-ice/metadata?p=&pv=&m=` returns HTTP 400 if not). macOS is tested only
by the `macos-latest` CI job (Apple Silicon, `stable` channel); no Vagrant/Dokken/EC2 config has a
macOS platform.

### macOS CI (`kitchen.proxy.yml` platform `macos-latest`)

Mirrors `windows-latest`: a `pre_converge` hook installs omnibus Chef 18 from its DMG (guarded by
`/opt/chef/bin/chef-client`), and `provisioner.chef_client_path` is pinned to
`/opt/chef/bin/chef-client`. The pin is required: Kitchen's POSIX discovery tries
`/usr/local/bin/chef-client` and `/opt/hab/pkgs/chef/chef-infra-client/*/*/bin/chef-client` before
`/opt/chef/bin/chef-client`, and the runner's Habitat-based Chef Workstation populates `/opt/hab`.

The test cookbook uses the resource's `stable` default on every platform. `multi-version` runs
only in Dokken CI: its keep-one cleanup would touch Workstation's chef-infra-client dependency in
the shared Habitat tree on the proxy runners.

SSH is enabled with `launchctl load -w /System/Library/LaunchDaemons/ssh.plist`
(`systemsetup -setremotelogin on` needs Full Disk Access). A non-interactive SSH shell on macOS has
no `/usr/local/bin` in `PATH`, so the InSpec profiles, the idempotency step and the
`remove-omnibus` hook call `/usr/local/bin/chef-client` by full path. InSpec's `package` resource
queries Homebrew on macOS, so the profiles check `pkgutil --pkg-info` receipts instead.

**`kitchen-ec2` has no built-in `opensuse` `Aws::StandardPlatform`.** An unrecognized platform name
silently falls back to an Ubuntu AMI with no error, so `kitchen.ec2.yml`'s `opensuse-leap-16` pins an
explicit `image_id`. Any future non-standard name must do the same unless it is one of kitchen-ec2's
registered families (rhel/centos/alma/rocky/debian/ubuntu/amazon/amazon2/amazon2023/fedora/windows/
macos/freebsd).

**openSUSE Leap 15.6 is EOL and its AWS AMI delisted** — `opensuse-leap-15` is absent from
`kitchen.ec2.yml` but still present in `kitchen.yml` and `kitchen.dokken.yml`.

**Never run the Dokken + EC2 matrix concurrently against the same checkout** — `chef-cli`
read-modify-writes `Policyfile.lock.json` with no interprocess locking, so concurrent converges
corrupt it (`NoMethodError: undefined method '[]' for nil`). Run serially or use per-combo copies.

### The `remove-omnibus` `post_converge` Hook

`remove_omnibus` defers on the first converge (`running_under_omnibus?` stays true for the whole
life of the converging process), so a single converge can never complete the removal. This is
expected. `kitchen.yml`'s `remove-omnibus` suite therefore carries a `lifecycle: post_converge:`
hook running a second, separate chef-client invocation against the cookbook's own stable binlink
(`chef_client_binlink_path`), bypassing Test Kitchen's executable discovery, which would keep
resolving back to the omnibus path. Do not remove the hook or try to finish removal in one converge.

**The hook must be wrapped in `sh -c '...'` under Dokken** — kitchen-dokken's transport execs a raw
argv array with no shell, so `export FOO=1; ...` fails with `exec: "export": executable file not
found in $PATH`. Vagrant's ssh transport already runs a shell, so the wrapper is a harmless no-op
there. The hook also probes for `/opt/kitchen/client.rb` (Dokken sandbox root) and falls back to
`/tmp/kitchen` (Vagrant), since both drivers share this one `kitchen.yml`.

**A `remote:` lifecycle hook needs credentials on the TRANSPORT, not just the driver.**
`kitchen.proxy.yml` (the Windows CI config) declares `host`/`port`/`username`/`password` on the
`proxy` driver, and that is enough for converge/verify only because
`Kitchen::Driver::SSHBase#backcompat_merged_state` copies them into the connection.
`Kitchen::LifecycleHook::Remote#run` calls `instance.transport.connection(state_file.read)`
directly, with no such merge — so the winrm transport sees `password: nil` and dies with
`WinRM::ConnectionOpts#validate_required_fields': password is a required option` before the hook
runs at all. `kitchen.proxy.yml`'s `windows-latest` platform therefore repeats the credentials under
an explicit `transport:` block. Any new kitchen config growing a `remote:` hook needs the same.
Verified live: with this in place the hook connects and runs; without it the suite never gets past
`ConnectionOpts#validate_required_fields`.

**A `remote:` hook — and `kitchen exec` — opens a shell that inherits NOTHING from the kitchen
host.** `CHEF_LICENSE` / `HAB_LICENSE` exported in CI reach the kitchen process, not the target, so
chef-client stops at an interactive `Do you accept the 1 product license? [yes/No/quit]` for Habitat
and exits 1. Both variants of the hook, and the workflow's Habitat-backed idempotency step,
therefore set the license variables inline in the remote command. The Linux CI job never hit this
because it passes them explicitly via `docker exec -e`. This is not the same failure as the missing
transport credentials above — it appears only after those are fixed.

**Keep it scoped to the `remove-omnibus` suite — never move it to top level.** Lifecycle-hook
`includes`/`excludes` match on PLATFORM name only (`Kitchen::LifecycleHook::Base#should_run?`), so a
top-level hook cannot skip a suite and would re-run every suite's recipe. That is fatal for
`multi-version`, which installs an older version, then a newer one, then lets `cleanup` remove the
older: a second pass sees the older missing, reinstalls it over the newer, and kills the chef-client
process executing out of it (`Docker Exec (135)`).

The hook has one `remote:` for Linux/macOS and one for Windows, discriminated by `excludes:`/`includes:`
on platform name; both lists enumerate the same Windows names — `windows-2022`, `windows-2025`,
`windows-11`, `windows-latest`, `windows-11-arm` — spanning `kitchen.yml`, `kitchen.ec2.yml` and
`kitchen.proxy.yml`.
A Windows platform missing from `excludes:` would silently get the Linux
`sh -c` variant and fail. `localhost` and `macos-latest` (proxy) are deliberately in
neither list, so they receive the Linux variant, which picks `/usr/local/bin/chef-client` on Darwin.

Two things keep every other suite from needing a second pass, and both must hold:

- **No suite except `remove-omnibus` may declare `chef_client_updater_enterprise_remove_omnibus`.**
  Any recipe declaring it needs a second pass to finish, and CI's own second run would then be the
  thing performing the deferred `/opt/chef` deletions — reporting resources updated and failing the
  `0/N resources updated` assertion. The `default` recipe was moved off it for exactly this reason.
- **Nothing may install a gem at converge time** (see "Dependencies").

### CI Idempotency Checks

`.github/workflows/integration.yml` runs Dokken, ubuntu, macOS and Windows jobs. The macOS job
mirrors the ubuntu one, checking `/usr/local/bin/chef-client` resolves under `/opt/hab/pkgs` and
excluding `multi-version` from the idempotency step only. All three non-Dokken jobs run the same six
suites as Dokken; never drop a suite to get a job green.

**Ubuntu `localhost` job (real runner as converge target).** `chef-workstation-enterprise` (which
provides Kitchen and depends on `test-kitchen`) declares `Conflicts: chef-ice`, so it cannot live on
the machine chef-ice is installed on, and removing it removes Kitchen. Kitchen therefore comes from
Habitat on the runner: the workflow installs the Habitat CLI (its installer fetches `chef/hab`, so
it needs the token) and then `chef/chef-test-kitchen-enterprise` with `--channel current`, the only
channel that holds it (not `stable`), plus its companion `chef/chef-cli` (also `current` only).
The Kitchen package bundles `test-kitchen`, `kitchen-chef-enterprise`, `kitchen-inspec`, `inspec-core`
and `net-ssh` (the proxy driver and SSH transport) but not the `chef-cli` executable that the Policyfile
provisioner needs ("cannot find the chef-cli executables or the chef/chef-cli hab package"); the step
asserts the gems and `kitchen list` shows `Proxy ChefInfra Inspec Ssh`. Neither package depends on a
chef-infra-client release, so nothing on this job needs the cleanup dependent skip beyond what the
suites install. `test_user` logs in with an ephemeral ed25519 key (`machine_key`, `ssh_key` in
`kitchen.proxy.yml`); `usermod -p '*'` is needed so sshd accepts a key login for a passwordless
account. No `--force-conflicts` is needed or wanted on the omnibus install. macOS and Windows still
use `machine_pass`.

**macOS CA bundle workaround (CI only).** The chef-ice 19.4.46.1 macOS DMG is a product bug: the
Habitat Ruby behind `/usr/local/bin/chef-client` has OpenSSL `DEFAULT_CERT_FILE` pointing at a
non-existent `core/openssl/.../ssl/cert.pem` and the binstub sets no `SSL_CERT_FILE`, so every HTTPS
call fails `certificate verify failed (unable to get local issuer certificate)` (proven in a VM;
Linux is unaffected). The macOS second-run step and the `remove-omnibus` `post_converge` hook
(Darwin only, `uname -s`) therefore export `SSL_CERT_FILE` read from the binlinked release's
`RUNTIME_ENVIRONMENT`, fail loudly if the file is missing, and keep verification on. It is
deliberately NOT worked around in cookbook runtime code. Remove it when the DMG is fixed upstream.

- **Linux (Dokken)** — a second top-level `kitchen converge` would always re-bootstrap via
  kitchen-dokken's hardcoded `chef_binary: /opt/chef/bin/chef-client` regardless of what the first
  converge installed, so it can never validate real second-run idempotency. Instead the step
  `docker exec`s the cookbook's own stable binlink (`/bin/chef-client`, resolved to confirm it
  is Habitat-backed) and requires `0/N resources updated`. Excluded: `multi-version` only, which
  installs a different Habitat version every converge and is never idempotent by design.
- **Windows (`kitchen.proxy.yml`, platform `windows-latest`)** — mirrors the Linux job: it invokes
  the cookbook's own stable binlink (`C:\hab\bin\chef-client.bat`) against the existing Kitchen
  sandbox via `kitchen exec`, and requires `0/N resources updated`. `kitchen exec` is used rather
  than a bare shell command so the run goes over the same WinRM transport/account as the converge
  and therefore resolves the same `%TEMP%\kitchen` sandbox; it propagates a non-zero exit code when
  the command fails (verified). Do NOT go back to a plain second `kitchen converge` — Test Kitchen
  re-bootstraps via the provisioner's own omnibus chef-client (`product_name: chef`,
  `product_version: "18"`) regardless of what the first converge installed, so it can never validate
  real second-run idempotency.

  `multi-version` is excluded for the same reason as on Linux, and its verifier accounts for a
  Workstation-owned release that cleanup must skip.

  `remove-omnibus` **is** checked here. Its `post_converge` hook has already completed the deferred
  omnibus removal by the time this step runs, so this run is what proves the end state actually
  settles rather than merely that the hook ran. `scheduler-fix` **is** checked here too, now that
  `Helpers#chef_client_hab_binary_path` short-circuits to `C:\hab\bin\chef-client.bat` on Windows —
  the same value Chef core's `chef_binary_path` default resolves to, so the scheduled task no longer
  flips on every converge. Do not reintroduce either exclusion to paper over a regression in that
  alignment; see "Scheduler Reconvergence".

## A Release Counts Only With Its `IDENT`

A Habitat release directory counts as installed only when it holds a regular (non-symlink) `IDENT`
file (written by the Habitat package build, never by this stack). `hab_pkg_dirs` uses
`Helpers#regular_ident?` (`!File.symlink?` and `File.file?`), matching migrate-ice's
`installedHabChefClients` (`os.Lstat`, which also requires the `chef-client` launcher). The
installer scripts (`-f`) still follow symlinks. It marks a usable release, not proof every file
arrived.

The early return in `action :install` compares the pin with the NEWEST complete release only
(`hab_pkg_dirs(pkg).last`, newest in version-then-release order, nil-guarded when nothing is installed). The native package database or
`hab pkg path` can report a version whose directory has no `IDENT` (an interrupted migration), and
returning early there reports "up to date" while the verification never runs, so those sources are
not consulted. Do not compare against *any* release (`.any?`): a rollback pin while a newer release
exists must reach the install path so the binlink and schedulers are repointed. Do not
reintroduce `current_installed_version` / `hab pkg list` here.

Behaviour when the pinned version is registered but its release has no `IDENT` (verified per
platform with the option-A builds):

- **RPM** — repaired. `rpm -U --replacepkgs` re-runs `%post`; migrate-ice treats the release as
  not installed, removes that exact incomplete directory and re-extracts it.
- **macOS** — repaired. The `dmg_package` guard is the `IDENT`-aware release check, so the pkg is
  reinstalled and its postinstall runs migrate-ice, which re-extracts the release.
- **DEB** — repaired. `dpkg_package` sees the version registered and skips, so a guarded
  `execute` runs `dpkg -i` on the same `.deb` (`DEBIAN_FRONTEND=noninteractive`), which re-runs
  `postinst configure`; migrate-ice re-extracts the release.
- **Windows** — repaired. `windows_package` sees the product registered and skips, so a guarded
  `execute` runs `msiexec /i <msi> REINSTALL=ALL REINSTALLMODE=vamus` with the install properties
  (`TARGETDIR=<windows_fs_root>\`, `CHEF_SKIP_OLD_RELEASE_REMOVAL=1`, conditional `CHEF_PRESERVE_OMNIBUS=1` /
  `CHEF_SKIP_BINLINKING=1`), returns `[0, 3010]`. The MSI must carry the file name Windows
  Installer recorded at install (`Helpers#windows_msi_package_name`, COM `ProductInfo(...,
  'PackageName')`); a `remote_file` copies the download to that name when it differs. Verified on
  the VM: another name → 1603 `SECREPAIR: Error determining package source type`; ProductCode-only
  repair (`amus` or `mus`) → 1706 once the original MSI is gone; recorded name + `vamus` → 0.
  Do not switch to a ProductCode-only repair or drop the staging step. `vamus` is what passed;
  `amus` with the recorded name was not tried. Do not use `msiexec /fa`: in the tested invocation the
  properties never reached the MSI execution and migrate-ice removed the older release. Do not
  create an empty `IDENT`, which would hide an incomplete release. MSIs built before the
  old-release-removal fix still delete older releases on upgrade (accepted, documented risk).

## Release Order Is Version, Then Release

`Helpers#hab_pkg_dirs` is the one place release order is decided; every consumer takes `.last` of it
or filters it (`hab_pkg_dir_for` for `latest` and for a pin, `install`'s early return, `binlinks`,
`Helpers#chef_client_hab_binary_path` for schedulers, `cleanup`'s retention, `hab_binary`).
**Release order is version-then-release, matching `hab pkg list` (`PackageIdent::by_parts_cmp`); do
not reintroduce timestamp-only sorting, and do not sort release directories anywhere else.** The two
orders disagree when a lower version has a newer timestamp, e.g. a rebuild of 19.4.46 made after
19.4.46.1: timestamp order would pick the rebuild as "newest", the early return would then accept
a pin of 19.4.46, and `latest` and `cleanup` would keep the wrong release.

`Helpers#hab_release_sort_key` follows habitat_core's `version_sort`: dot-separated numbers compare
numerically (19.4.9 < 19.4.10), missing trailing numbers are zero (19.4.46 < 19.4.46.1), a version
with an extension (`-alpha1`) ranks below the same numbers without one and extensions compare as text,
then the release breaks ties. Habitat calls an unparseable version "less than" anything, which is not
a total order; here such a directory gets a leading `0` in the key and sorts below every valid
version without raising. It is deliberately not `Gem::Version`, which rejects extensions Habitat
accepts (`1.0.0-rc.0`) and ranks prereleases differently. `spec/unit/libraries/helpers_spec.rb` pins the
rules; the resource specs use an inverted-timestamp fixture.

## Local Dokken Testing (Apple Silicon)

`kitchen.dokken.yml`'s `provisioner.clean_dokken_sandbox: false` is **required and permanent** —
kitchen-dokken otherwise wipes the bind-mounted `/opt/kitchen` sandbox (backing
`Chef::Config[:file_cache_path]`) after every converge, breaking idempotency for
`remote_file[chef-ice-*]` locally and on GitHub Actions.

To run Dokken suites on Apple Silicon, force the container architecture via kitchen-dokken's driver
`platform` option — `DOCKER_DEFAULT_PLATFORM` does NOT work, because kitchen-dokken uses the
`docker-api` gem's raw socket calls, not the `docker` CLI (the only thing honoring that env var):

```yaml
driver:
  platform: linux/amd64
```

Only force `linux/amd64` when specifically testing x86_64. CI otherwise uses native runners:
`ubuntu-latest` for x86_64 and `ubuntu-24.04-arm` for ARM64 (AlmaLinux 9 and Ubuntu 24.04).
Because this repo sets
`KITCHEN_LOCAL_YAML` explicitly (bypassing the usual `kitchen.local.yml` auto-merge), temporary
edits must go directly into `kitchen.dokken.yml`.

`CHEF_LICENSE_KEY` and `HAB_AUTH_TOKEN` are GitHub Actions repository **secrets**, matching the
destination repository (`chef/chef_client_updater_enterprise`), which has no `vars.CHEF_LICENSE_KEY`.
Workflows read `secrets.CHEF_LICENSE_KEY` (reusable workflows get it through `secrets: inherit`) and
there is no `gh` command that reads a secret back, so local runs take the key from the maintainer's
own license file instead. Never write either value into `run:` text; pass it through `env:`.
