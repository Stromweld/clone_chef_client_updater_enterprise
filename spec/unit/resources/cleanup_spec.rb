# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'

describe 'chef_client_updater_enterprise_cleanup' do
  let(:root) { '/hab/pkgs/chef/chef-infra-client' }
  let(:dirs) do
    [
      "#{root}/19.1.0/20260101090000",
      "#{root}/19.2.0/20260201090000",
      "#{root}/19.3.0/20260301090000",
    ]
  end

  def stub_installed_dirs(root, dirs)
    allow(::File).to receive(:directory?).and_call_original
    allow(::File).to receive(:directory?).with(root).and_return(true)
    allow(::Dir).to receive(:glob).and_call_original
    allow(::Dir).to receive(:glob).with("#{root}/*/*").and_return(dirs)
    dirs.each { |d| allow(::File).to receive(:directory?).with(d).and_return(true) }
    allow(::File).to receive(:file?).and_call_original
    dirs.each { |d| allow(::File).to receive(:file?).with("#{d}/IDENT").and_return(true) }
  end

  def stub_running_ident(gem_path)
    chef_spec = instance_double(Gem::Specification, full_gem_path: gem_path)
    allow(Gem).to receive(:loaded_specs).and_return('chef' => chef_spec)
  end

  # cleanup.rb drives removal via a plain `execute` resource (not the built-in
  # `habitat_package`, whose own idempotency check cannot distinguish a specific
  # non-latest installed version — see the comment in cleanup.rb for why). Several
  # `execute["remove Habitat package ..."]` resources share the same resource type
  # but differ by name (the full ident is baked into the resource name itself),
  # so — unlike the old habitat_package-based test — a plain type/name matcher
  # is inherently unambiguous per ident already. Collect the full set for clarity.
  def removed_idents(chef_run)
    execs = chef_run.resource_collection.all_resources.select do |r|
      r.resource_name == :execute && r.name.start_with?('remove Habitat package ')
    end
    execs.map { |r| r.name.delete_prefix('remove Habitat package ') }
  end

  context 'fewer installed versions than keep_versions' do
    let(:chef_run) do
      stub_installed_dirs(root, dirs[0..0])
      stub_running_ident('/hab/pkgs/chef/chef-infra-client/19.1.0/20260101090000/lib/ruby/gems/3.1.0/gems/chef-19.1.0')

      converge_resource do
        chef_client_updater_enterprise_cleanup 'trim' do
          keep_versions 2
        end
      end
    end

    it 'removes nothing' do
      expect(removed_idents(chef_run)).to be_empty
    end
  end

  context 'more installed versions than keep_versions' do
    let(:chef_run) do
      stub_installed_dirs(root, dirs)
      stub_running_ident('/hab/pkgs/chef/chef-infra-client/19.3.0/20260301090000/lib/ruby/gems/3.1.0/gems/chef-19.3.0')

      converge_resource do
        chef_client_updater_enterprise_cleanup 'trim' do
          keep_versions 1
        end
      end
    end

    it 'removes every version older than the retained count, by full ident' do
      expect(removed_idents(chef_run)).to contain_exactly(
        'chef/chef-infra-client/19.1.0/20260101090000',
        'chef/chef-infra-client/19.2.0/20260201090000'
      )
    end

    it 'keeps the newest version' do
      expect(removed_idents(chef_run)).to_not include('chef/chef-infra-client/19.3.0/20260301090000')
    end

    it 'each removal execute resource actually targets the full ident, not just the version' do
      removal = chef_run.resource_collection.all_resources.find do |r|
        r.resource_name == :execute && r.name == 'remove Habitat package chef/chef-infra-client/19.1.0/20260101090000'
      end
      expect(removal.command).to include('chef/chef-infra-client/19.1.0/20260101090000')
    end
  end

  context 'the currently running version is also the oldest, scheduled for removal' do
    let(:chef_run) do
      stub_installed_dirs(root, dirs)
      # Running from the OLDEST installed version — would normally be pruned first.
      stub_running_ident('/hab/pkgs/chef/chef-infra-client/19.1.0/20260101090000/lib/ruby/gems/3.1.0/gems/chef-19.1.0')

      converge_resource do
        chef_client_updater_enterprise_cleanup 'trim' do
          keep_versions 1
        end
      end
    end

    it 'never removes the version the currently running process was loaded from' do
      expect(removed_idents(chef_run)).to_not include('chef/chef-infra-client/19.1.0/20260101090000')
    end

    it 'still removes other old versions' do
      expect(removed_idents(chef_run)).to include('chef/chef-infra-client/19.2.0/20260201090000')
    end
  end

  context 'habitat_package is misconfigured without an origin (malformed ident)' do
    let(:root) { '/hab/pkgs/chef-infra-client' }
    let(:dirs) { ["#{root}/19.1.0/20260101090000", "#{root}/19.2.0/20260201090000"] }

    let(:chef_run) do
      stub_installed_dirs(root, dirs)
      stub_running_ident('/opt/chef/embedded/lib/ruby/gems/3.1.0/gems/chef-19.0.0')

      converge_resource do
        chef_client_updater_enterprise_cleanup 'trim' do
          habitat_package 'chef-infra-client'
          keep_versions 1
        end
      end
    end

    # The shared `habitat_package` property in resources/_partials.rb constrains
    # the value to a bare `origin/name` ident, so this is now rejected up front
    # with an actionable message rather than silently degrading into "nothing was
    # cleaned up" at converge time. `resources/cleanup.rb` still carries its own
    # malformed-ident guard as defense in depth.
    it 'is rejected by property validation rather than silently cleaning nothing up' do
      expect { chef_run }.to raise_error(
        Chef::Exceptions::ValidationFailed, /habitat_package/
      )
    end
  end

  context 'keep_versions is set below 1' do
    let(:chef_run) do
      stub_installed_dirs('/hab/pkgs/chef/chef-infra-client', [])

      converge_resource do
        chef_client_updater_enterprise_cleanup 'trim' do
          keep_versions 0
        end
      end
    end

    it 'is rejected rather than removing every installed version' do
      expect { chef_run }.to raise_error(
        Chef::Exceptions::ValidationFailed, /keep_versions/
      )
    end
  end

  # Real temp-dir Habitat tree (hab_pkg_root pointed at it) so DEPS/TDEPS scanning
  # runs against actual files, the way Habitat writes them.
  context 'a release another installed Habitat package depends on' do
    let(:tmp) { Dir.mktmpdir('hab-pkgs') }
    let(:pkgs) { File.join(tmp, 'pkgs') }
    let(:root) { File.join(pkgs, 'chef/chef-infra-client') }
    let(:old_ident) { 'chef/chef-infra-client/19.4.46/20261016182430' }
    let(:mid_ident) { 'chef/chef-infra-client/19.4.46.1/20261101000000' }
    let(:new_ident) { 'chef/chef-infra-client/19.4.46.1/20261210085019' }
    let(:dependent_ident) { 'chef/chef-workstation/25.1.1/20261016200000' }

    def make_pkg(ident, files = {})
      dir = File.join(pkgs, ident)
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, 'IDENT'), "#{ident}\n")
      files.each { |name, content| File.write(File.join(dir, name), content) }
    end

    before do
      allow_any_instance_of(ChefClientUpdaterEnterprise::Helpers).to receive(:hab_pkg_root) { |_, pkg| File.join(pkgs, pkg) }
      allow_any_instance_of(ChefClientUpdaterEnterprise::Helpers).to receive(:hab_binary).and_return('/hab/bin/hab')
      stub_running_ident('/opt/chef/embedded/lib/ruby/gems/3.1.0/gems/chef-19.0.0')
      make_pkg(old_ident)
      make_pkg(mid_ident)
      make_pkg(new_ident)
    end

    after { FileUtils.remove_entry(tmp) }

    let(:chef_run) do
      converge_resource do
        chef_client_updater_enterprise_cleanup 'trim' do
          keep_versions 1
        end
      end
    end

    context 'listed in the dependent package DEPS' do
      before { make_pkg(dependent_ident, 'DEPS' => "#{old_ident}\ncore/other/1.0.0/20260101000000\n") }

      it 'declares no uninstall for the release and warns naming the dependent' do
        expect(Chef::Log).to receive(:warn).with(/Skipping #{Regexp.escape(old_ident)}.*#{Regexp.escape(dependent_ident)}/)
        expect(removed_idents(chef_run)).to contain_exactly(mid_ident)
      end
    end

    context 'listed only in the dependent package TDEPS' do
      before { make_pkg(dependent_ident, 'DEPS' => "core/other/1.0.0/20260101000000\n", 'TDEPS' => "#{old_ident}\r\n") }

      it 'still counts as a dependent' do
        expect(Chef::Log).to receive(:warn).with(/Skipping #{Regexp.escape(old_ident)}.*#{Regexp.escape(dependent_ident)}/)
        expect(removed_idents(chef_run)).to contain_exactly(mid_ident)
      end
    end

    context 'with no dependents' do
      before { make_pkg(dependent_ident, 'DEPS' => "core/other/1.0.0/20260101000000\n", 'TDEPS' => "core/other/1.0.0/20260101000000\n") }

      it 'declares an uninstall for every release beyond the retained count' do
        expect(removed_idents(chef_run)).to contain_exactly(old_ident, mid_ident)
      end
    end

    context 'when the dependent directory has no regular IDENT' do
      before do
        make_pkg(dependent_ident, 'DEPS' => "#{old_ident}\n")
        File.delete(File.join(pkgs, dependent_ident, 'IDENT'))
      end

      it 'ignores it, as it is not an installed package' do
        expect(removed_idents(chef_run)).to contain_exactly(old_ident, mid_ident)
      end
    end
  end

  # Retention follows version-then-release order (hab pkg list order): the release kept
  # with keep_versions 1 is the highest VERSION, even when an older version was built
  # later. Real tree, inverted timestamps.
  context 'an older version has a newer release timestamp than the highest version' do
    let(:tmp) { Dir.mktmpdir('hab-pkgs') }
    let(:pkgs) { File.join(tmp, 'pkgs') }
    let(:rebuilt_ident) { 'chef/chef-infra-client/19.4.46/20261220000000' }
    let(:highest_ident) { 'chef/chef-infra-client/19.4.46.1/20261210084600' }
    let(:oldest_ident) { 'chef/chef-infra-client/19.4.45/20261001000000' }

    def make_pkg(ident, files = {})
      dir = File.join(pkgs, ident)
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, 'IDENT'), "#{ident}\n")
      files.each { |name, content| File.write(File.join(dir, name), content) }
    end

    before do
      allow_any_instance_of(ChefClientUpdaterEnterprise::Helpers).to receive(:hab_pkg_root) { |_, pkg| File.join(pkgs, pkg) }
      allow_any_instance_of(ChefClientUpdaterEnterprise::Helpers).to receive(:hab_binary).and_return('/hab/bin/hab')
      stub_running_ident('/opt/chef/embedded/lib/ruby/gems/3.1.0/gems/chef-19.0.0')
      [rebuilt_ident, highest_ident, oldest_ident].each { |ident| make_pkg(ident) }
    end

    after { FileUtils.remove_entry(tmp) }

    let(:chef_run) do
      converge_resource do
        chef_client_updater_enterprise_cleanup 'trim' do
          keep_versions 1
        end
      end
    end

    it 'keeps the highest version and removes the older ones, including the newer-timestamped rebuild' do
      expect(removed_idents(chef_run)).to contain_exactly(rebuilt_ident, oldest_ident)
    end

    it 'keeps the two highest versions with keep_versions 2' do
      run = converge_resource do
        chef_client_updater_enterprise_cleanup 'trim' do
          keep_versions 2
        end
      end
      expect(removed_idents(run)).to contain_exactly(oldest_ident)
    end

    context 'when the running chef-client is the older rebuilt release' do
      before { stub_running_ident("/hab/pkgs/#{rebuilt_ident}/lib/ruby/gems/3.1.0/gems/chef-19.4.46") }

      it 'never removes the running release' do
        expect(removed_idents(chef_run)).to contain_exactly(oldest_ident)
      end
    end

    context 'when another installed package depends on the older rebuilt release' do
      before { make_pkg('chef/chef-workstation/25.1.1/20261016200000', 'TDEPS' => "#{rebuilt_ident}\n") }

      it 'skips that release and still removes the rest' do
        expect(removed_idents(chef_run)).to contain_exactly(oldest_ident)
      end
    end
  end
end
