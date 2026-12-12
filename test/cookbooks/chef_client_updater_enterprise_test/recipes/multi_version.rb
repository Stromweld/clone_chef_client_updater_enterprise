# frozen_string_literal: true
#
# Cookbook:: chef_client_updater_enterprise_test
# Recipe:: multi_version
#
# Tests the side-by-side upgrade scenario:
#   1. Install an older, pinned chef-ice baseline (no binlinks, no scheduler reconvergence)
#   2. Record the Habitat releases present on disk in a marker file
#   3. Install the latest stable version next to it
#   4. Binlink to the newest version present on disk
#   5. Cleanup, keeping only that newest version
#
# The baseline is a pre-fix release used only as the upgrade SOURCE (the supported floor is
# 19.4.46.1, see AGENTS.md "Install: Native Installers Own the Migration"). It is 19.3.15 rather
# than 19.4.46 because the Commercial Download API resolves a request for 19.4.46 to
# 19.4.46.1 on every platform (there is no separate 19.4.46 package), and `chef/*` Habitat
# packages cannot be downloaded without a Builder token. 19.3.15 is the newest published
# release below the floor.
#
# macOS publishes no DMG older than 19.4.46.1, so no baseline is installed there. The release
# the runner's Chef Workstation already keeps under /opt/hab plays the older side-by-side role;
# the verifier proves it is recorded here and survives cleanup (it is a Habitat dependency).
#
# Kitchen passes the same baseline to the verifier. The marker file lets the verifier prove
# which releases existed BEFORE the upgrade and cleanup ran, so it cannot pass vacuously.
baseline = node['chef_client_updater_enterprise']['upgrade_baseline']
hab_root = '/hab'
hab_root = 'C:/hab' if windows?
hab_root = '/opt/hab' if platform?('mac_os_x')
marker = windows? ? 'C:/chef-ice-multi-version-releases.txt' : '/tmp/chef-ice-multi-version-releases.txt'
pkg_glob = "#{hab_root}/pkgs/chef/chef-infra-client/*/*"

baseline_key = node['chef_client_updater_enterprise']['license_key']
linux = !windows? && !platform?('mac_os_x')

if baseline && windows?
  chef_client_updater_enterprise_install "install chef-ice #{baseline}" do
    version baseline
    manage_binlinks false
    update_scheduler_resources false
    license_key baseline_key
  end
elsif baseline && linux
  # The pre-fix rpm/deb installers ignore /tmp/chef_env and cannot be told to leave a mounted
  # /opt/chef alone (migrate-ice fails to unmount it in the Dokken containers, or waits for the
  # running omnibus chef-client), so the package is unpacked without its scripts and migrate-ice
  # is run directly with the flags the fixed installers pass. This is test-only seeding of the
  # upgrade SOURCE; the cookbook under test installs everything after it.
  deb = platform_family?('debian')
  baseline_pkg = ::File.join(Chef::Config[:file_cache_path], "chef-ice-#{baseline}-baseline.#{deb ? 'deb' : 'rpm'}")
  baseline_meta = {}
  baseline_present = -> { Dir.glob("/hab/pkgs/chef/chef-infra-client/#{baseline}/*/IDENT").any? }

  ruby_block 'look up the pre-fix baseline package' do
    block do
      require 'json'
      require 'chef/http/simple'
      machine = node['kernel']['machine'] == 'arm64' ? 'aarch64' : node['kernel']['machine']
      query = URI.encode_www_form('p' => deb ? 'ubuntu' : 'el', 'm' => machine, 'v' => baseline,
                                  'direct' => 'true', 'license_id' => baseline_key)
      body = Chef::HTTP::Simple.new('https://chefdownload-commercial.chef.io').get("/stable/chef-ice/metadata?#{query}")
      baseline_meta.merge!(JSON.parse(body))
    end
    not_if { baseline_present.call }
    sensitive true
  end

  remote_file baseline_pkg do
    source lazy { baseline_meta['url'] }
    retries 5
    retry_delay 30
    verify { |path| Chef::Digester.checksum_for_file(path) == baseline_meta['sha256'] }
    sensitive true
    not_if { baseline_present.call }
  end

  execute "unpack chef-ice #{baseline} without its install scripts" do
    command deb ? ['dpkg', '--unpack', baseline_pkg] : ['rpm', '-U', '--noscripts', baseline_pkg]
    not_if { baseline_present.call }
  end

  execute "migrate chef-ice #{baseline} with migrate-ice" do
    # migrate-ice decides "existing install" by running `chef-client --version` from PATH and
    # then REQUIRES --fresh-install when it finds none (otherwise it exits 0 without extracting
    # anything) and REJECTS it when it finds one. The Dokken omnibus bootstrap puts no
    # chef-client on PATH; real hosts do. Mirror that detection. The omnibus install is
    # preserved either way.
    command lazy {
      existing =
        begin
          probe = Mixlib::ShellOut.new('chef-client', '--version', timeout: 120)
          probe.run_command
          probe.exitstatus.zero?
        rescue Errno::ENOENT
          false
        end
      bundle = ::Dir.glob("/hab/migration/bundle/chef-ice-#{baseline}-*.tar.gz").first
      "/hab/migration/bin/migrate-ice apply airgap#{' --fresh-install' unless existing} --preserve-omnibus --fstab ignore #{bundle}"
    }
    environment('HAB_LICENSE' => 'accept-no-persist', 'CHEF_LICENSE_KEY' => baseline_key.to_s)
    live_stream true
    returns [0]
    not_if { baseline_present.call }
  end
end

# Written once: a later converge must not overwrite the record of what existed before cleanup.
ruby_block 'record chef-infra-client releases present before the upgrade' do
  not_if { ::File.exist?(marker) }
  block do
    idents = Dir.glob(pkg_glob).select { |d| File.file?("#{d}/IDENT") }.map { |d| d.split('/').last(4).join('/') }.sort
    if baseline && !platform?('mac_os_x') && idents.none? { |i| i.split('/')[2] == baseline }
      log = '/var/log/chef19migrate.log'
      tail = ::File.exist?(log) ? ::File.readlines(log).last(40).join : 'no migrate-ice log'
      raise "baseline #{baseline} was not installed: #{idents.inspect}\n#{tail}"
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
