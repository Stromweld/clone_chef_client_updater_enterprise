default['chef_client_updater_enterprise']['license_key'] = ENV.fetch('CHEF_LICENSE_KEY', nil)
# TODO: switch back to 'stable' once it publishes a chef-ice release >= 19.4.46.1.
# The cookbook refuses releases older than 19.4.46.1; current resolves to 19.4.56.
default['chef_client_updater_enterprise']['channel'] = 'current'
