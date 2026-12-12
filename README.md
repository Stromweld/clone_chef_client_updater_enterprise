# chef_client_updater_enterprise cookbook

Installs and manages Chef Infra Client via `chef-ice` native OS packages resolved through [Chef's Commercial Download API](https://docs.chef.io/download/commercial/), creates [Habitat](https://www.habitat.sh/) binlinks for `chef/chef-infra-client`, and handles cleanup of legacy omnibus installations.

## Requirements

Chef Infra Client >= 17.0 (required for the `use` partial DSL).

chef-ice releases **19.4.46.1 and newer** on Linux (rpm/deb), macOS (dmg) and Windows (msi). Older
releases are unsupported but not blocked by the cookbook; do not pin or mirror them. The version
you migrate from (any omnibus Chef Infra Client) does not matter. With `download_url` and
`version 'latest'`, macOS reads the version from the downloaded `.pkg` metadata for idempotency.

The cookbook and its test suites use the `stable` channel by default.

| Platform | Stable chef-ice architectures |
| --- | --- |
| Linux | `x86_64`, `aarch64` |
| Windows | `x86_64`. The cookbook requests `aarch64` on Windows ARM64, but the native MSI has not been published yet. |
| macOS 14+ | Apple Silicon (`arm64`) only. Intel Macs are not supported. |

On macOS Habitat lives under `/opt/hab` and binlinks go to `/usr/local/bin`.

## Resources

- [chef_client_updater_enterprise_install](documentation/resources/install.md)
- [chef_client_updater_enterprise_binlinks](documentation/resources/binlinks.md)
- [chef_client_updater_enterprise_cleanup](documentation/resources/cleanup.md)
- [chef_client_updater_enterprise_remove_omnibus](documentation/resources/remove_omnibus.md)
- [chef_client_updater_enterprise_scheduler_reconvergence](documentation/resources/scheduler_reconvergence.md)

## Usage

Set the `CHEF_LICENSE_KEY` environment variable on your nodes, then use the install resource:

```ruby
chef_client_updater_enterprise_install 'default'
```

`CHEF_LICENSE_KEY` must be exported wherever the converge runs (Test Kitchen drivers, CI runners,
production nodes) — the `install` resource's `license_key` property defaults to reading it from the
environment, and the installer's migration fails without a valid key.

This downloads the latest stable `chef-ice` package and installs it with the native installer
(`rpm_package`, `dpkg_package`, `dmg_package` or `windows_package`), which runs the migration itself,
preserving any previously installed `chef-ice` version and the legacy omnibus install, and creates
Habitat binlinks. Installer settings are passed via `/tmp/chef_env` (root-only, deleted by the
installer) on Linux/macOS and MSI properties on Windows.

To leave binlinking entirely to you (the installer is told to skip it too):

```ruby
chef_client_updater_enterprise_install 'default' do
  manage_binlinks false
end
```

`preserve_omnibus false` is ignored, with a warning, while chef-client itself runs from the omnibus
install; use `chef_client_updater_enterprise_remove_omnibus` on a later run instead. The running `chef-client` process is **not** re-executed or
replaced — the new client takes effect on the next chef-client run. If the node has a
`chef_client_cron`/`chef_client_launchd`/`chef_client_systemd_timer`/`chef_client_scheduled_task`
schedule declared, the install resource repoints it at the newly installed client so that next
scheduled run picks it up.

To also clean up old versions and remove a legacy omnibus installation:

```ruby
chef_client_updater_enterprise_install 'default'

chef_client_updater_enterprise_cleanup 'default' do
  keep_versions 1
end

chef_client_updater_enterprise_remove_omnibus 'default'
```

See [documentation/resources/install.md](documentation/resources/install.md) for details on the multi-version preservation and scheduler reconvergence mechanisms.

## Testing

This cookbook uses Test Kitchen with Vagrant, Dokken, and live EC2 drivers:

```bash
# Vagrant (kitchen.yml)
kitchen converge

# Dokken (kitchen.dokken.yml)
KITCHEN_LOCAL_YAML=kitchen.dokken.yml kitchen converge

# Live EC2 (kitchen.ec2.yml) — required for platforms without a Vagrant/Dokken box,
# e.g. windows-2022 and rhel-9. Requires AWS credentials and a Chef license key.
KITCHEN_LOCAL_YAML=kitchen.ec2.yml CHEF_LICENSE_KEY=<your-license-key> kitchen converge
```

GitHub Actions (`.github/workflows/integration.yml`) runs Dokken suites on x86_64 Linux and
ARM64 Ubuntu and AlmaLinux containers on a native ARM64 runner. The proxy jobs run on
`ubuntu-latest`, `macos-latest`, and `windows-latest`, installing omnibus Chef 18 before converging
to exercise migration; the Ubuntu job runs Test Kitchen from Habitat and converges the runner itself
over SSH, because Chef Workstation conflicts with chef-ice. Every platform runs the same six suites.
The `multi-version` suite starts from the Habitat package `chef/chef-infra-client/19.4.46` (installed
by the workflow with `HAB_AUTH_TOKEN` before Kitchen runs), upgrades to the latest stable and
checks that cleanup removed the old release unless another installed Habitat package (the runner's
Chef Workstation on macOS and Windows) depends on it. It tests a Habitat release transition, not a
native package-to-package upgrade.

The Windows matrix includes `windows-11-arm`, excluded until native stable ARM64 builds of
chef-ice, Chef Workstation, and omnibus Chef 18 are available. Remove the matrix exclusion to
enable those jobs.

## License

Apache-2.0
