# frozen_string_literal: true
#
# Cookbook:: chef_client_updater_enterprise_test
# Recipe:: multi_version
#
# Tests version-pinned upgrade scenario:
#   1. Install a pinned version, no binlinks, no scheduler reconvergence
#   2. Install the latest stable version
#   3. Binlink to the newest version present on disk
#   4. Cleanup, keeping only that newest version
#
# Kitchen passes the same baseline to the verifier so it can distinguish a
# side-by-side upgrade from a converge while stable still points at the baseline.
pinned_chef_ice_version = node['chef_client_updater_enterprise']['upgrade_baseline']

chef_client_updater_enterprise_install "install chef-ice #{pinned_chef_ice_version}" do
  version pinned_chef_ice_version
  manage_binlinks false
  update_scheduler_resources false
  license_key node['chef_client_updater_enterprise']['license_key']
end

chef_client_updater_enterprise_install 'install latest' do
  license_key node['chef_client_updater_enterprise']['license_key']
end

# Binlink to the newest version installed above
chef_client_updater_enterprise_binlinks 'binlink chef-ice'

# Cleanup, keep only the most recent version
chef_client_updater_enterprise_cleanup 'keep latest version'
