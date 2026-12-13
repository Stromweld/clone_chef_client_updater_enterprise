# frozen_string_literal: true
#
# InSpec Integration Test:: multi-version
#
# Verifies the side-by-side upgrade driven by the `multi_version` recipe: the Habitat package
# chef/chef-infra-client/<baseline> is installed by the CI workflow before Kitchen runs, the
# releases on disk are recorded in a marker file, then an UNPINNED `latest` is installed,
# binlinks are pointed at the newest release and cleanup keeps only that one. A release another
# installed Habitat package depends on (the runner's Chef Workstation on macOS and Windows)
# must be SKIPPED by cleanup, so the verifier derives from the DEPS/TDEPS files which recorded
# releases must be gone and which must remain, and additionally pins the expected outcome per
# platform so a wrong derivation cannot hide a regression.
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

marker = os.windows? ? 'C:/chef-ice-multi-version-releases.txt' : '/tmp/chef-ice-multi-version-releases.txt'
pkgs_root = "#{hab_root}/pkgs"
pkg_root = "#{pkgs_root}/chef/chef-infra-client"

describe command("#{chef_client} --version") do
  its('exit_status') { should eq 0 }
  its('stdout') { should match(/Chef Infra Client/) }
  its('stdout') { should include(expected_version) } if expected_version
end

# Release idents ("chef/chef-infra-client/VERSION/RELEASE") currently on disk.
current_idents =
  if os.windows?
    powershell("Get-ChildItem -Directory '#{pkg_root}/*' | Get-ChildItem -Directory | ForEach-Object { 'chef/chef-infra-client/' + $_.Parent.Name + '/' + $_.Name }").stdout
  else
    command("find #{pkg_root} -mindepth 2 -maxdepth 2 -type d | sed 's|^#{hab_root}/pkgs/||'").stdout
  end.lines.map(&:strip).reject(&:empty?).sort

# Installed packages whose DEPS/TDEPS list `ident` (one ident per line).
dependents_of = lambda do |ident|
  out =
    if os.windows?
      powershell("Get-ChildItem -Path '#{pkgs_root}' -Recurse -Include DEPS,TDEPS -File -ErrorAction SilentlyContinue | " \
                 "Select-String -Pattern ('^' + [regex]::Escape('#{ident}') + '\\s*$') | ForEach-Object { $_.Path }").stdout
    else
      command("grep -lxF -- '#{ident}' #{pkgs_root}/*/*/*/*/DEPS #{pkgs_root}/*/*/*/*/TDEPS 2>/dev/null").stdout
    end
  out.lines.map(&:strip).reject(&:empty?)
end

# The marker was written by the recipe after the baseline install and before the
# upgrade and cleanup. Without it nothing proves a side-by-side ever existed.
describe file(marker) do
  it { should exist }
end

recorded = file(marker).content.to_s.lines.filter_map { |l| l.strip.delete_prefix('ident=') if l.start_with?('ident=') }
final_idents = expected_version ? current_idents.select { |i| i.split('/')[2] == expected_version } : []
older = recorded.reject { |i| i.split('/')[2] == expected_version }

if baseline
  describe 'recorded releases before the upgrade' do
    subject { recorded.map { |i| i.split('/')[2] } }
    it { should include(baseline) }
  end
end

describe 'releases that existed before the upgrade' do
  subject { older }
  it { should_not be_empty }
end

# Per-platform truth for the baseline release. The macOS and Windows runners have Chef Workstation
# installed, which depends on a chef-infra-client 19.4.46 release, so cleanup must keep it there.
# Linux targets (Dokken containers and the real Ubuntu runner) have nothing depending on it, so
# cleanup must remove it. `expected_baseline_kept` overrides the default for a target that differs.
expected_kept = input('expected_baseline_kept', value: os.windows? || os.darwin?)
baseline_idents = older.select { |i| i.split('/')[2] == baseline }
if baseline
  describe 'baseline release recorded before the upgrade' do
    subject { baseline_idents }
    it { should_not be_empty }
  end

  baseline_idents.each do |ident|
    describe "dependents of #{ident}" do
      subject { dependents_of.call(ident).empty? }
      it(expected_kept ? 'are present, so cleanup must keep the release' : 'are absent, so cleanup must remove the release') do
        should eq(!expected_kept)
      end
    end
  end
end

older.each do |ident|
  owners = dependents_of.call(ident)
  if owners.empty?
    # Cleanup must have removed it.
    describe file("#{pkgs_root}/#{ident}") do
      it { should_not exist }
    end
  else
    # Another installed package depends on it, so cleanup must have skipped it.
    describe file("#{pkgs_root}/#{ident}/IDENT") do
      it("is kept because #{owners.length} package(s) depend on #{ident}") { should exist }
    end
  end
end

if expected_version
  describe 'newest release' do
    subject { final_idents }
    its('length') { should eq 1 }
  end

  final_idents.each do |ident|
    describe file("#{pkgs_root}/#{ident}/IDENT") do
      it { should be_file }
      it { should_not be_symlink }
    end
  end

  describe 'retained chef-infra-client releases' do
    subject { current_idents }
    it 'are the newest release plus any older release another package depends on' do
      kept = older.reject { |i| dependents_of.call(i).empty? }
      should eq((final_idents + kept).uniq.sort)
    end
  end
else
  describe 'retained chef-infra-client release vs latest published chef-ice' do
    skip 'could not resolve the latest published chef-ice version ' \
         '(CHEF_LICENSE_KEY unset or Commercial Download API unreachable)'
  end
end

describe file(chef_client) do
  it { should exist }
  if os.windows?
    its('content') { should match(%r{hab[\\/]pkgs[\\/]chef[\\/]chef-infra-client[\\/]#{Regexp.escape(expected_version)}[\\/]}) } if expected_version
  else
    it { should be_symlink }
    its('link_path') { should include("#{pkg_root}/#{expected_version}/") } if expected_version
  end
end
