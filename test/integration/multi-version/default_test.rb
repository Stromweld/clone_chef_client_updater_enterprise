# frozen_string_literal: true
#
# InSpec Integration Test:: multi-version
#
# Verifies the pinned-upgrade scenario driven by the `multi_version` recipe: an
# pinned chef-ice is installed first, then an UNPINNED `latest`;
# binlinks are pointed at the newest version and cleanup keeps only that one.
#
# The second install is deliberately unpinned, so the version that must survive
# cleanup changes whenever a newer chef-ice is promoted to stable. Rather than
# hardcoding it here (which rots silently until someone notices), this profile
# asks the Commercial Download API what `latest` currently resolves to.

require 'json'
require 'net/http'
require 'uri'

title 'multi-version upgrade verification'

# Call the binlink by its full path because the remote shell may not have it in PATH.
hab_root, chef_client =
  if os.windows?
    ['C:/hab', 'C:/hab/bin/chef-client.bat']
  elsif os.darwin?
    ['/opt/hab', '/usr/local/bin/chef-client']
  else
    ['/hab', '/bin/chef-client']
  end

# Resolves the latest stable chef-ice version.
#
# `/versions/latest` is used rather than `/metadata` because it takes no
# platform parameters at all — the InSpec runner's own OS is irrelevant here and
# there is no platform name needing an alias (see AGENTS.md, "Commercial
# Download API"). The call runs on the runner, not the target.
#
# Returns nil on ANY failure so an unreachable API degrades to a visible skip
# rather than a spurious cookbook failure. The license key is never placed in a
# message or exception, only in the query string.
def published_latest_version(license_key)
  return if license_key.to_s.empty?

  uri = URI('https://chefdownload-commercial.chef.io/stable/chef-ice/versions/latest')
  uri.query = URI.encode_www_form('license_id' => license_key)

  response = Net::HTTP.get_response(uri)
  return unless response.is_a?(Net::HTTPSuccess)

  version = JSON.parse(response.body)
  version.is_a?(String) && !version.empty? ? version : nil
rescue StandardError
  nil
end

# An explicit input lets an airgapped run bypass the network call.
baseline = input('upgrade_baseline', value: nil)
pinned = input('expected_chef_ice_version', value: nil)
expected_version = pinned.is_a?(String) && !pinned.empty? ? pinned : nil
expected_version ||= published_latest_version(ENV.fetch('CHEF_LICENSE_KEY', nil))

if baseline && expected_version == baseline
  describe 'side-by-side stable upgrade' do
    skip "stable is still at the upgrade baseline (#{baseline}); no newer release to test"
  end
end

describe command("#{chef_client} --version") do
  its('exit_status') { should eq 0 }
  its('stdout') { should match(/Chef Infra Client/) }
  its('stdout') { should include(expected_version) } if expected_version
end

if os.linux? || os.darwin? || os.windows?
  pkg_root = "#{hab_root}/pkgs/chef/chef-infra-client"
  installed =
    if os.windows?
      powershell("Get-ChildItem -Directory -Name '#{pkg_root}'")
    else
      command("ls -1 #{pkg_root}")
    end
  retained_dirs = installed.stdout.lines.map(&:strip).reject(&:empty?)
  retained_version = retained_dirs.grep(/\A\d+(\.\d+)*\z/).max_by { |v| Gem::Version.new(v) }

  describe retained_dirs do
    it { should_not be_empty }
  end

  describe 'retained chef-infra-client version count' do
    subject { retained_dirs.length }
    it { should eq 1 }
  end

  describe 'retained chef-infra-client version vs latest published chef-ice' do
    if expected_version
      subject { retained_version }
      it { should eq expected_version }
    else
      skip 'could not resolve the latest published chef-ice version ' \
           '(CHEF_LICENSE_KEY unset or Commercial Download API unreachable)'
    end
  end

  describe file(chef_client) do
    it { should exist }
    if os.windows?
      if retained_version
        its('content') { should match(%r{hab[\\/]pkgs[\\/]chef[\\/]chef-infra-client[\\/]#{Regexp.escape(retained_version)}[\\/]}) }
      end
    else
      it { should be_symlink }
      its('link_path') { should include("#{pkg_root}/") }
      its('link_path') { should include("#{pkg_root}/#{retained_version}/") } if retained_version
    end
  end

  if baseline && expected_version && expected_version != baseline
    describe file("#{pkg_root}/#{baseline}") do
      it { should_not exist }
    end
  end
end
