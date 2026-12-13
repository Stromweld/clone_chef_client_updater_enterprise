# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require 'fileutils'

# Unit coverage for chef_client_updater_enterprise_binlinks (see AGENTS.md "Binlinks").
#
# The resource declares `file`, `execute`, `directory` and `windows_path` resources whose
# idempotency lives entirely in their guards, so the specs converge the resource and
# evaluate those guards (`should_skip?`) and lazy commands directly. The Habitat package
# directories, the hab binary and the binlink path are stubbed at the helper level; the
# binlink itself (symlink, regular file or .bat shim) is a real file in a temp directory,
# so the guards run their real File/IO code.
describe 'chef_client_updater_enterprise_binlinks' do
  let(:pkg) { 'chef/chef-infra-client' }
  let(:tmp) { Dir.mktmpdir('binlinks-spec') }
  let(:link) { File.join(tmp, 'chef-client') }

  after { FileUtils.remove_entry(tmp) if File.exist?(tmp) }

  # `dirs` are hab_pkg_dirs-style release directories, oldest first.
  def stub_helpers(dirs:, link_path: link, hab: '/hab/bin/hab')
    helpers = ChefClientUpdaterEnterprise::Helpers
    allow_any_instance_of(helpers).to receive(:hab_pkg_dirs).and_return(dirs)
    allow_any_instance_of(helpers).to receive(:hab_binary).and_return(hab)
    allow_any_instance_of(helpers).to receive(:chef_client_binlink_path).and_return(link_path)
    allow_any_instance_of(helpers).to receive(:windows_machine_fs_root).and_return(nil)
  end

  def binlinks_run(platform, os_version, **props)
    action = props.delete(:action) || :create
    converge_resource(platform: platform, version: os_version) do
      chef_client_updater_enterprise_binlinks 'default' do
        props.each { |k, v| send(k, v) }
        action action
      end
    end
  end

  def resource(run, type, name)
    run.find_resource(type, name)
  end

  def execute_for(run, name = 'hab pkg binlink chef-client')
    resource(run, :execute, name)
  end

  describe 'on Linux and macOS' do
    shared_examples 'a unix binlink' do |platform, os_version, root|
      let(:old_dir) { "#{root}/19.4.46/20260101000000" }
      let(:new_dir) { "#{root}/19.4.61/20260601120000" }
      let(:old_ident) { "#{pkg}/19.4.46/20260101000000" }
      let(:new_ident) { "#{pkg}/19.4.61/20260601120000" }

      before { stub_helpers(dirs: [old_dir, new_dir]) }

      let(:run) { binlinks_run(platform, os_version) }

      it 'binlinks the newest complete release when version is latest' do
        expect(execute_for(run).command).to eq("/hab/bin/hab pkg binlink --force #{new_ident} chef-client")
      end

      it 'binlinks the explicitly requested older release' do
        run = binlinks_run(platform, os_version, version: '19.4.46')
        expect(execute_for(run).command).to eq("/hab/bin/hab pkg binlink --force #{old_ident} chef-client")
      end

      it 'passes the Habitat license acceptance in the environment' do
        expect(execute_for(run).environment).to eq('HAB_LICENSE' => 'accept-no-persist')
      end

      it 'raises a diagnostic listing the installed dirs when no release matches the version' do
        # The execute's not_if guard resolves the ident too, so it fails at converge time.
        expect { binlinks_run(platform, os_version, version: '19.9.9') }
          .to raise_error(Chef::Exceptions::ValidationFailed, /'19\.9\.9' not found.*Installed dirs: #{Regexp.escape(old_dir)}, #{Regexp.escape(new_dir)}/)
      end

      it 'raises when the lazy command runs with no installed release' do
        stub_helpers(dirs: [])
        expect { execute_for(binlinks_run(platform, os_version)).command }
          .to raise_error(Chef::Exceptions::ValidationFailed, /No installed Habitat package found/)
      end

      it 'does nothing while no release is installed' do
        stub_helpers(dirs: [])
        expect(execute_for(binlinks_run(platform, os_version)).should_skip?(:run)).to be_truthy
      end

      context 'the execute guard' do
        it 'runs when the link is missing' do
          expect(execute_for(run).should_skip?(:run)).to be_falsey
        end

        it 'skips when the link already points into the resolved release' do
          File.symlink("#{new_dir}/bin/chef-client", link)
          expect(execute_for(run).should_skip?(:run)).to be_truthy
        end

        it 'runs when the link points at another release' do
          File.symlink("#{old_dir}/bin/chef-client", link)
          expect(execute_for(run).should_skip?(:run)).to be_falsey
        end

        it 'skips when the link points at the pinned older release' do
          File.symlink("#{old_dir}/bin/chef-client", link)
          expect(execute_for(binlinks_run(platform, os_version, version: '19.4.46')).should_skip?(:run)).to be_truthy
        end

        it 'runs when the pinned older release is requested but the link names the newest' do
          File.symlink("#{new_dir}/bin/chef-client", link)
          expect(execute_for(binlinks_run(platform, os_version, version: '19.4.46')).should_skip?(:run)).to be_falsey
        end

        it 'runs when the destination is a regular file' do
          File.write(link, '#!/bin/sh')
          expect(execute_for(run).should_skip?(:run)).to be_falsey
        end

        it 'does not match a release whose version merely starts with the resolved one' do
          File.symlink("#{root}/19.4.610/20260601120000/bin/chef-client", link)
          expect(execute_for(run).should_skip?(:run)).to be_falsey
        end
      end

      context 'the stale destination file guard' do
        let(:stale) { resource(run, :file, link) }

        it 'deletes a stale regular file such as an old omnibus binary' do
          File.write(link, 'omnibus')
          expect(stale.action).to eq([:delete])
          expect(stale.should_skip?(:delete)).to be_falsey
        end

        it 'keeps a correct symlink' do
          File.symlink("#{new_dir}/bin/chef-client", link)
          expect(stale.should_skip?(:delete)).to be_truthy
        end

        it 'keeps a stale symlink for hab pkg binlink --force to replace' do
          File.symlink("#{old_dir}/bin/chef-client", link)
          expect(stale.should_skip?(:delete)).to be_truthy
        end

        it 'keeps a directory' do
          FileUtils.mkdir(link)
          expect(stale.should_skip?(:delete)).to be_truthy
        end

        it 'does nothing when the destination is absent' do
          expect(stale.should_skip?(:delete)).to be_truthy
        end

        it 'keeps a regular file when force is false' do
          File.write(link, 'omnibus')
          kept = resource(binlinks_run(platform, os_version, force: false), :file, link)
          expect(kept.should_skip?(:delete)).to be_truthy
        end
      end

      it 'declares no Windows resources' do
        names = run.resource_collection.all_resources.map(&:to_s)
        expect(names.grep(/windows_path|directory\[/)).to be_empty
        expect(names).to_not include('execute[hab pkg binlink chef-client windows]')
      end
    end

    context 'Linux' do
      it_behaves_like 'a unix binlink', 'ubuntu', '22.04', '/hab/pkgs/chef/chef-infra-client'
    end

    context 'macOS' do
      it_behaves_like 'a unix binlink', 'mac_os_x', '12', '/opt/hab/pkgs/chef/chef-infra-client'
    end
  end

  # Release order is version first, then release timestamp. Real tree (not stubbed
  # hab_pkg_dirs) so the shared comparator decides; the 19.4.46 directories carry
  # NEWER timestamps than 19.4.46.1.
  describe 'with an older version that has a newer release timestamp' do
    let(:root) { File.join(tmp, 'pkgs', pkg) }
    let(:ident_old_a) { "#{pkg}/19.4.46/20261101000000" }
    let(:ident_old_b) { "#{pkg}/19.4.46/20261220000000" }
    let(:ident_new) { "#{pkg}/19.4.46.1/20261210084600" }

    before do
      [ident_old_a, ident_old_b, ident_new].each do |ident|
        dir = File.join(tmp, 'pkgs', ident)
        FileUtils.mkdir_p(dir)
        File.write(File.join(dir, 'IDENT'), "#{ident}\n")
      end
      helpers = ChefClientUpdaterEnterprise::Helpers
      allow_any_instance_of(helpers).to receive(:hab_pkg_root) { |_, name| File.join(tmp, 'pkgs', name) }
      allow_any_instance_of(helpers).to receive(:hab_binary).and_return('/hab/bin/hab')
      allow_any_instance_of(helpers).to receive(:chef_client_binlink_path).and_return(link)
    end

    it "links the highest version for 'latest'" do
      expect(execute_for(binlinks_run('ubuntu', '22.04')).command)
        .to eq("/hab/bin/hab pkg binlink --force #{ident_new} chef-client")
    end

    it 'links the newest release of exactly the pinned older version' do
      expect(execute_for(binlinks_run('ubuntu', '22.04', version: '19.4.46')).command)
        .to eq("/hab/bin/hab pkg binlink --force #{ident_old_b} chef-client")
    end

    it 'treats a link into the highest version as current for latest' do
      File.symlink(File.join(tmp, 'pkgs', ident_new, 'bin/chef-client'), link)
      expect(execute_for(binlinks_run('ubuntu', '22.04')).should_skip?(:run)).to be_truthy
    end
  end

  describe 'on Windows' do
    let(:root) { 'C:/hab/pkgs/chef/chef-infra-client' }
    let(:old_dir) { "#{root}/19.3.15/20260101000000" }
    let(:new_dir) { "#{root}/19.4.61/20260601120000" }
    let(:shim) { File.join(tmp, 'chef-client.bat') }
    let(:run) { binlinks_run('windows', '2022') }
    let(:cmd_name) { 'hab pkg binlink chef-client windows' }
    let(:win_exe) { 'C:/hab/pkgs/chef/hab/1.0.0/20260101000000/bin/hab.exe' }

    before { stub_helpers(dirs: [old_dir, new_dir], link_path: shim, hab: win_exe) }

    # What `hab pkg binlink` writes: a .bat that names the package directory with backslashes.
    def write_shim(dir)
      File.write(shim, "@echo off\r\n\"#{dir.tr('/', '\\')}\\bin\\chef-client.bat\" %*\r\n")
    end

    it 'creates the Habitat bin directory' do
      expect(run.find_resource(:directory, 'C:\hab\bin').action).to eq([:create])
    end

    it 'binlinks the newest release as a .bat with a quoted hab.exe' do
      expect(execute_for(run, cmd_name).command)
        .to eq("\"#{win_exe}\" pkg binlink --force #{pkg}/19.4.61/20260601120000 chef-client.bat")
    end

    it 'binlinks the pinned older release' do
      run = binlinks_run('windows', '2022', version: '19.3.15')
      expect(execute_for(run, cmd_name).command)
        .to eq("\"#{win_exe}\" pkg binlink --force #{pkg}/19.3.15/20260101000000 chef-client.bat")
    end

    it 'raises a diagnostic listing the installed dirs when no release matches' do
      expect { binlinks_run('windows', '2022', version: '19.9.9') }
        .to raise_error(Chef::Exceptions::ValidationFailed, /Installed dirs: #{Regexp.escape(old_dir)}, #{Regexp.escape(new_dir)}/)
    end

    it 'sets FS_ROOT for hab' do
      expect(execute_for(run, cmd_name).environment).to include('HAB_LICENSE' => 'accept-no-persist', 'FS_ROOT' => 'C:\\')
    end

    it 'declares no Linux-style link handling' do
      names = run.resource_collection.all_resources.map(&:to_s)
      expect(names).to_not include('execute[hab pkg binlink chef-client]')
      expect(names).to_not include("file[#{shim}]")
    end

    it 'does nothing while no release is installed' do
      stub_helpers(dirs: [], link_path: shim, hab: win_exe)
      expect(execute_for(binlinks_run('windows', '2022'), cmd_name).should_skip?(:run)).to be_truthy
    end

    context 'the .bat shim guard' do
      def skip?(run = self.run)
        execute_for(run, cmd_name).should_skip?(:run)
      end

      it 'is a no-op when the shim names the resolved release' do
        write_shim(new_dir)
        expect(skip?).to be_truthy
      end

      it 'relinks when the shim is missing' do
        expect(skip?).to be_falsey
      end

      it 'relinks when the shim names an older release' do
        write_shim(old_dir)
        expect(skip?).to be_falsey
      end

      it 'is a no-op for the pinned older release when the shim names it' do
        write_shim(old_dir)
        expect(skip?(binlinks_run('windows', '2022', version: '19.3.15'))).to be_truthy
      end

      it 'relinks for a pinned older release when the shim names the newest' do
        write_shim(new_dir)
        expect(skip?(binlinks_run('windows', '2022', version: '19.3.15'))).to be_falsey
      end

      it 'does not let 19.4.61 match a shim naming 19.4.610' do
        write_shim("#{root}/19.4.610/20260601120000")
        expect(skip?).to be_falsey
      end

      it 'does not let a release prefix of the same version match a different release' do
        write_shim("#{root}/19.4.61/20260601999999")
        expect(skip?).to be_falsey
      end

      it 'does not let a release with an extra trailing character match' do
        write_shim("#{root}/19.4.61/202606011200001")
        expect(skip?).to be_falsey
      end

      it 'does not let a different origin ending in the same name match' do
        File.write(shim, '@"C:\hab\pkgs\xchef\chef-infra-client\19.4.61\20260601120000\bin\chef-client.bat" %*')
        expect(skip?).to be_falsey
      end

      it 'matches a shim written with backslashes against forward-slash package dirs' do
        File.write(shim, '@"C:\hab\pkgs\chef\chef-infra-client\19.4.61\20260601120000\bin\chef-client.bat" %*')
        expect(skip?).to be_truthy
      end
    end

    context 'the windows_path guard' do
      let(:path_resource) { run.find_resource(:windows_path, 'C:\hab\bin') }
      let(:load_dir) { File.join(tmp, 'load') }

      it 'adds the directory with :add' do
        expect(path_resource.action).to eq([:add])
      end

      # A stand-in win32/registry so the guard's `require` succeeds and its registry
      # read returns `value` (or raises), without a Windows host.
      def stub_machine_path(value = nil, error: nil)
        FileUtils.mkdir_p(File.join(load_dir, 'win32'))
        File.write(File.join(load_dir, 'win32', 'registry.rb'), "# stub\n")
        $LOAD_PATH.unshift(load_dir)
        key = double('environment key')
        reg = double('registry', :[] => value)
        allow(key).to receive(:open) do |*_, &blk|
          raise error if error

          blk.call(reg)
        end
        stub_const('Win32::Registry::HKEY_LOCAL_MACHINE', key)
      end

      after do
        $LOAD_PATH.delete(load_dir)
        $LOADED_FEATURES.reject! { |f| f.end_with?('win32/registry.rb') && f.start_with?(load_dir) }
      end

      it 'skips when the Machine PATH contains the directory' do
        stub_machine_path('C:\Windows;C:\hab\bin;C:\other')
        expect(path_resource.should_skip?(:add)).to be_truthy
      end

      it 'matches the directory case-insensitively' do
        stub_machine_path('c:\windows;C:\HAB\BIN')
        expect(path_resource.should_skip?(:add)).to be_truthy
      end

      it 'adds when the Machine PATH lacks the directory' do
        stub_machine_path('C:\Windows;C:\other')
        expect(path_resource.should_skip?(:add)).to be_falsey
      end

      it 'does not match a longer directory that merely starts with it' do
        stub_machine_path('C:\hab\bin2;C:\hab')
        expect(path_resource.should_skip?(:add)).to be_falsey
      end

      it 'falls back to ENV PATH when the registry read raises' do
        stub_machine_path(error: Errno::EACCES)
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:[]).with('PATH').and_return('C:\Windows;C:\hab\bin')
        expect(path_resource.should_skip?(:add)).to be_truthy
      end

      it 'falls back to ENV PATH when win32/registry is unavailable' do
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:[]).with('PATH').and_return('C:\Windows;c:\hab\BIN')
        expect(path_resource.should_skip?(:add)).to be_truthy
        allow(ENV).to receive(:[]).with('PATH').and_return('C:\Windows')
        expect(path_resource.should_skip?(:add)).to be_falsey
      end
    end
  end

  describe ':remove' do
    {
      'Linux' => %w(ubuntu 22.04),
      'macOS' => %w(mac_os_x 12),
      'Windows' => %w(windows 2022),
    }.each do |label, (platform, os_version)|
      it "deletes the chef-client binlink on #{label}" do
        stub_helpers(dirs: [])
        run = binlinks_run(platform, os_version, action: :remove)
        expect(run.find_resource(:file, link).action).to eq([:delete])
      end
    end

    it 'declares no hab binlink commands' do
      stub_helpers(dirs: [])
      names = binlinks_run('ubuntu', '22.04', action: :remove).resource_collection.all_resources.map(&:to_s)
      expect(names.grep(/execute\[/)).to be_empty
    end
  end
end
