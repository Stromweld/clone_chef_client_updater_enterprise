
# chef_client_updater_enterprise_cleanup

[back to resource list](../../README.md#resources)

Prunes old Habitat package versions of Chef Infra Client, keeping only the newest releases (highest version first, then release timestamp, the order of `hab pkg list`). Enumerates installed versions via a filesystem glob under the Habitat package root (no `hab` CLI dependency for listing) and removes the oldest entries beyond the retention count.

Removal is driven directly via `hab pkg uninstall <origin>/<name>/<version>/<release>` (the full ident) through an `execute` resource, **not** Chef's built-in `habitat_package` resource. `habitat_package`'s own idempotency check (`Chef::Provider::Package::Habitat#installed_version`) shells out to `hab pkg path <bare origin/name>`, which resolves whatever Habitat currently considers the active/latest package for that name — not the specific, possibly-older version being removed. When multiple versions coexist on disk (the normal case this cookbook exists to support), that check can report an older version as "not installed" even though its directory is still present, silently no-opping the removal. Driving `hab pkg uninstall` directly against the full ident sidesteps this ambiguity entirely. Each `execute` resource carries its own `only_if { File.directory?(...) }` guard (checked against the actual Habitat package directory) for correct idempotency reporting, and `HAB_LICENSE=accept-no-persist` is supplied via `environment` so the command never blocks on an interactive license prompt.

The Habitat ident backing the *currently running* `chef-client` process is always excluded from removal, even if it would otherwise fall outside the retained count — removing it out from under the running process would break the converge.

A release that another installed Habitat package depends on is skipped, with a warning naming the dependent package(s), rather than failing the converge. Habitat refuses to uninstall such a release (`It is a dependency of N packages`); the typical case is the `chef/chef-infra-client` release that Chef Workstation itself is built on. The dependency is detected before any uninstall by scanning the `DEPS` and `TDEPS` files of every other installed package directory (one with a regular `IDENT` file) under the Habitat package root, so it behaves the same on Linux, macOS and Windows. Any other uninstall failure still fails the converge.

Introduced: v0.1.0

## Actions

- `:cleanup` — Remove old Habitat package versions beyond the retention count (default)

## Properties

| Name | Type | Default | Description |
| --- | --- | --- | --- |
| `habitat_package` | String | `'chef/chef-infra-client'` | Habitat package identifier to clean up. Must be a bare `origin/name` ident. |
| `version` | String | `'latest'` | Accepted via the shared property partial but not used by this resource. |
| `windows_target_dir` | String | `FS_ROOT`, then `SystemDrive` | Windows drive root used for package lookup and uninstall; see [Windows installation drive](install.md#windows-installation-drive). |
| `keep_versions` | Integer | `1` | Number of newest Habitat releases to retain, ordered by version and then release (the order of `hab pkg list`), not by install time. Must be `1` or greater. |

## Examples

Clean up old versions, keeping only the latest:

```ruby
chef_client_updater_enterprise_cleanup 'default'
```

Keep the two most recent versions:

```ruby
chef_client_updater_enterprise_cleanup 'default' do
  keep_versions 2
end
```
