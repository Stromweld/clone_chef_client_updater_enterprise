# frozen_string_literal: true
#
# Cookbook:: chef_client_updater_enterprise_test
# Recipe:: multi_version
#
# Tests the side-by-side upgrade scenario:
#   1. Record the Habitat releases already present on disk in a marker file, and fail unless the
#      baseline is one of them
#   2. Install the latest stable version next to it
#   3. Binlink to the newest version present on disk
#   4. Cleanup, keeping only that newest version (and any older release another installed Habitat
#      package depends on)
#
# The baseline is the Habitat package chef/chef-infra-client/19.4.46, installed by the CI workflow
# BEFORE Kitchen runs (`hab pkg install`, authenticated with the repository's HAB_AUTH_TOKEN, which
# never reaches Chef or the target's environment). It is the upgrade SOURCE: the Commercial Download
# API resolves a request for 19.4.46 to 19.4.46.1 on every platform, so no native 19.4.46 package
# exists. This therefore exercises a Habitat release transition, not a native package-to-package
# upgrade. Where the runner's Chef Workstation already depends on that same release (macOS and
# Windows), the install is a no-op and cleanup must keep the release instead of removing it.
#
# Kitchen passes the same baseline to the verifier. The marker file lets the verifier prove
# which releases existed BEFORE the upgrade and cleanup ran, so it cannot pass vacuously.
baseline = node['chef_client_updater_enterprise']['upgrade_baseline']
hab_root = '/hab'
hab_root = 'C:/hab' if windows?
hab_root = '/opt/hab' if platform?('mac_os_x')
marker = windows? ? 'C:/chef-ice-multi-version-releases.txt' : '/tmp/chef-ice-multi-version-releases.txt'
pkg_glob = "#{hab_root}/pkgs/chef/chef-infra-client/*/*"

# Written once: a later converge must not overwrite the record of what existed before cleanup.
ruby_block 'record chef-infra-client releases present before the upgrade' do
  not_if { ::File.exist?(marker) }
  block do
    idents = Dir.glob(pkg_glob).select { |d| File.file?("#{d}/IDENT") }.map { |d| d.split('/').last(4).join('/') }.sort
    if baseline && idents.none? { |i| i.split('/')[2] == baseline }
      raise "baseline chef/chef-infra-client/#{baseline} was not installed before the test (the workflow " \
            "installs it with `hab pkg install`): #{idents.inspect}"
    end

    File.write(marker, idents.map { |i| "ident=#{i}\n" }.join)
  end
end

chef_client_updater_enterprise_install 'install latest' do
  license_key node['chef_client_updater_enterprise']['license_key']
end

# Binlink to the newest version installed above
chef_client_updater_enterprise_binlinks 'binlink chef-ice'

# Cleanup, keep only the most recent version
chef_client_updater_enterprise_cleanup 'keep latest version'
