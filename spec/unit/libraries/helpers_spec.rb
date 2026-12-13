# frozen_string_literal: true

require 'spec_helper'
require_relative '../../../libraries/helpers'
require 'fileutils'

# Minimal double exposing the platform-introspection DSL methods Helpers relies on
# (windows?/platform?/platform_family?) without requiring a full Chef run context.
class HelpersTestHost
  include ChefClientUpdaterEnterprise::Helpers

  attr_accessor :fake_windows, :fake_platform, :fake_platform_family, :fake_node

  def initialize
    @fake_windows = false
    @fake_platform = nil
    @fake_platform_family = []
    @fake_node = {}
  end

  def windows?
    @fake_windows
  end

  def platform?(*names)
    names.include?(@fake_platform)
  end

  def platform_family?(*families)
    (families & @fake_platform_family).any?
  end

  def node
    @fake_node
  end
end

describe ChefClientUpdaterEnterprise::Helpers do
  subject(:host) { HelpersTestHost.new }

  describe 'Windows Habitat filesystem root' do
    before do
      host.fake_windows = true
      allow(host).to receive(:windows_machine_fs_root).and_return(nil)
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with('FS_ROOT').and_return(nil)
      allow(ENV).to receive(:[]).with('SystemDrive').and_return('C:')
    end

    it 'uses the Windows system drive on a new install, not a hardcoded C drive' do
      allow(ENV).to receive(:[]).with('SystemDrive').and_return('E:')
      expect(host.windows_msi_target_option).to eq('TARGETDIR=E:\\')
      expect(host.hab_pkg_root('chef/chef-infra-client')).to eq('E:/hab/pkgs/chef/chef-infra-client')
    end

    it 'uses an existing Machine FS_ROOT ahead of the current process environment' do
      allow(host).to receive(:windows_machine_fs_root).and_return('D:\\')
      allow(ENV).to receive(:[]).with('FS_ROOT').and_return('E:\\')
      expect(host.windows_msi_target_option).to eq('TARGETDIR=D:\\')
      expect(host.chef_client_binlink_path).to eq('D:\hab\bin\chef-client.bat')
      expect(host.hab_env['FS_ROOT']).to eq('D:\\')
    end

    it 'uses the process FS_ROOT when no Machine FS_ROOT exists' do
      allow(ENV).to receive(:[]).with('FS_ROOT').and_return('D:/')
      expect(host.windows_fs_root).to eq('D:\\')
    end

    it 'allows a configured drive for a new install' do
      allow(host).to receive(:new_resource).and_return(double(windows_target_dir: 'D:\\'))
      expect(host.windows_msi_target_option).to eq('TARGETDIR=D:\\')
      expect(host.chef_client_binlink_dir).to eq('D:\hab\bin')
    end

    it 'rejects moving an existing FS_ROOT to a different drive' do
      allow(host).to receive(:new_resource).and_return(double(windows_target_dir: 'D:\\'))
      allow(host).to receive(:windows_machine_fs_root).and_return('E:\\')
      expect { host.windows_fs_root }.to raise_error(Chef::Exceptions::ValidationFailed, /existing FS_ROOT/)
    end

    it 'does not relocate an existing system-drive Habitat store without FS_ROOT' do
      allow(host).to receive(:new_resource).and_return(double(windows_target_dir: 'D:\\'))
      allow(::File).to receive(:directory?).with('C:/hab/pkgs').and_return(true)
      expect { host.windows_fs_root }.to raise_error(Chef::Exceptions::ValidationFailed, /relocating Habitat/)
    end

    it 'quotes an existing FS_ROOT containing spaces and escapes the trailing backslash' do
      allow(host).to receive(:windows_machine_fs_root).and_return('D:\Chef Data')
      expect(host.windows_msi_target_option).to eq('TARGETDIR="D:\Chef Data\\\\"')
      expect(host.hab_pkg_root('chef/chef-infra-client')).to eq('D:/Chef Data/hab/pkgs/chef/chef-infra-client')
    end

    it 'rejects unsafe or relative FS_ROOT values' do
      ['D:\\..\\elsewhere', 'D:\\root" & bad', 'relative'].each do |root|
        allow(host).to receive(:windows_machine_fs_root).and_return(root)
        expect { host.windows_fs_root }.to raise_error(Chef::Exceptions::ValidationFailed, /absolute Windows/)
      end
    end
  end

  # omnitruck-service derives the package format from `p` via a fixed lookup table
  # and rejects any name missing from it with HTTP 400 "Unable to derive package
  # manager for platform '<name>'". Every expectation below was verified live
  # against chefdownload-commercial.chef.io, so this spec is the record of which
  # Ohai names actually need remapping. See AGENTS.md "Platform Names Sent to the
  # Commercial Download API".
  describe '#download_api_platform_info' do
    def set_platform(host, platform:, platform_version:, platform_family: [])
      host.fake_node = { 'platform' => platform, 'platform_version' => platform_version }
      host.fake_platform = platform
      host.fake_platform_family = platform_family
    end

    describe '#macos_dmg_package_version' do
      def stub_package_commands(package_info)
        commands = []
        allow(Mixlib::ShellOut).to receive(:new) do |*args, **_options|
          commands << args
          if args[1] == 'attach'
            mountpoint = args[args.index('-mountpoint') + 1]
            FileUtils.mkdir_p(mountpoint)
            FileUtils.touch(File.join(mountpoint, 'chef-ice.pkg'))
          elsif args[1] == '--expand'
            expanded = args[3]
            package_dir = File.join(expanded, 'chef-ice-core.pkg')
            FileUtils.mkdir_p(package_dir)
            File.write(File.join(package_dir, 'PackageInfo'), package_info)
          end
          double(run_command: nil, error!: nil)
        end
        commands
      end

      it 'reads the chef-ice version from expanded DMG package metadata and detaches the image' do
        commands = stub_package_commands(
          '<pkg-info identifier="io.chef.chef-ice.core" version="19.4.61"/>'
        )

        expect(host.macos_dmg_package_version('/tmp/chef-ice.dmg')).to eq('19.4.61')
        expect(commands.map { |command| command[1] }).to eq(%w(attach --expand detach))
      end

      it 'rejects a DMG without chef-ice package metadata' do
        commands = stub_package_commands('<pkg-info identifier="io.chef.other" version="19.4.61"/>')

        expect do
          host.macos_dmg_package_version('/tmp/other.dmg')
        end.to raise_error(Chef::Exceptions::ValidationFailed, /unique chef-ice version/)
        expect(commands.map { |command| command[1] }).to eq(%w(attach --expand detach))
      end
    end

    # These are the names the API rejects outright. almalinux and oracle are not
    # hypothetical: both are Kitchen-tested platforms for this cookbook.
    {
      'almalinux' => 'el',
      'oracle' => 'el',
      'oracleserver' => 'el',
      'scientific' => 'el',
      'xenserver' => 'el',
      'opensuse' => 'sles',
    }.each do |ohai_name, api_name|
      it "aliases #{ohai_name} to #{api_name}, which the API rejects otherwise" do
        set_platform(host, platform: ohai_name, platform_version: '9.4')
        expect(host.download_api_platform_info.first).to eq(api_name)
      end
    end

    # Verified to return HTTP 200 when sent verbatim, so remapping them would only
    # add cases that could drift out of sync with the API.
    %w(el redhat centos rocky fedora amazon suse sles opensuseleap debian ubuntu linuxmint windows mac_os_x).each do |ohai_name|
      it "passes #{ohai_name} through unchanged" do
        set_platform(host, platform: ohai_name, platform_version: '9.4')
        expect(host.download_api_platform_info.first).to eq(ohai_name)
      end
    end

    # ProductMetadata sets params.PlatformVersion = "" before the database lookup and
    # does not validate it, so pv cannot affect the response. Sending Ohai's raw value
    # keeps this method free of derivation logic that would look meaningful but never
    # change anything.
    it 'sends the raw platform_version, since the metadata endpoint discards pv' do
      set_platform(host, platform: 'ubuntu', platform_version: '24.04')
      expect(host.download_api_platform_info).to eq(%w(ubuntu 24.04))
    end

    it 'does not truncate a dotted platform_version to its major version' do
      set_platform(host, platform: 'almalinux', platform_version: '9.4')
      expect(host.download_api_platform_info).to eq(%w(el 9.4))
    end

    # Amazon Linux 2 used to be rewritten to el/7 and 2022/2023 kept as amazon. Since
    # pv is discarded and `amazon` is an accepted platform name, none of that changed
    # the response.
    it 'no longer special-cases Amazon Linux versions' do
      set_platform(host, platform: 'amazon', platform_version: '2')
      expect(host.download_api_platform_info).to eq(%w(amazon 2))

      set_platform(host, platform: 'amazon', platform_version: '2023')
      expect(host.download_api_platform_info).to eq(%w(amazon 2023))
    end
  end

  describe '#download_api_architecture' do
    # Verified live: p=mac_os_x&m=arm64 returns "Product information not found",
    # m=aarch64 returns the arm64 DMG.
    it 'sends Apple Silicon arm64 as aarch64' do
      host.fake_node = { 'kernel' => { 'machine' => 'arm64' } }
      expect(host.download_api_architecture).to eq('aarch64')
    end

    it 'normalizes the Windows ARM64 WMI SystemType passed through by older Ohai releases' do
      host.fake_node = { 'kernel' => { 'machine' => 'ARM64-based PC' } }
      expect(host.download_api_architecture).to eq('aarch64')
    end

    it 'sends the Windows AMD64 alias as x86_64' do
      host.fake_node = { 'kernel' => { 'machine' => 'AMD64' } }
      expect(host.download_api_architecture).to eq('x86_64')
    end

    it 'passes canonical architecture names through unchanged' do
      %w(x86_64 aarch64).each do |machine|
        host.fake_node = { 'kernel' => { 'machine' => machine } }
        expect(host.download_api_architecture).to eq(machine)
      end
    end
  end

  describe '#legacy_omnibus_symlinks' do
    around do |example|
      Dir.mktmpdir do |tmp|
        @bin = File.join(tmp, 'bin')
        @omnibus = File.join(tmp, 'opt', 'chef')
        FileUtils.mkdir_p([@bin, File.join(@omnibus, 'bin')])
        example.run
      end
    end

    it 'returns only symlinks that point into the omnibus directory' do
      File.symlink("#{@omnibus}/bin/knife", File.join(@bin, 'knife'))
      File.symlink('/opt/hab/pkgs/chef/chef-infra-client/19.4.46.1/1/bin/chef-client', File.join(@bin, 'chef-client'))
      File.symlink("#{@omnibus}-workstation/bin/chef", File.join(@bin, 'chef'))
      File.write(File.join(@bin, 'ohai'), '')

      expect(host.legacy_omnibus_symlinks(@bin, @omnibus)).to eq([File.join(@bin, 'knife')])
    end

    it 'returns an empty list when the directory does not exist' do
      expect(host.legacy_omnibus_symlinks(File.join(@bin, 'missing'), @omnibus)).to eq([])
    end
  end

  describe '#hab_pkg_root' do
    it 'returns the Windows path when windows?' do
      host.fake_windows = true
      expect(host.hab_pkg_root('chef/chef-infra-client')).to eq('C:/hab/pkgs/chef/chef-infra-client')
    end

    it 'returns the macOS path when platform is mac_os_x' do
      host.fake_platform = 'mac_os_x'
      expect(host.hab_pkg_root('chef/chef-infra-client')).to eq('/opt/hab/pkgs/chef/chef-infra-client')
    end

    it 'returns the Linux path otherwise' do
      expect(host.hab_pkg_root('chef/chef-infra-client')).to eq('/hab/pkgs/chef/chef-infra-client')
    end
  end

  describe '#chef_client_binlink_dir and #chef_client_binlink_path' do
    it 'uses C:\\hab\\bin and a .bat shim on Windows' do
      host.fake_windows = true
      expect(host.chef_client_binlink_dir).to eq('C:\hab\bin')
      expect(host.chef_client_binlink_path).to eq('C:\hab\bin\chef-client.bat')
    end

    it 'uses /usr/local/bin on macOS' do
      host.fake_platform = 'mac_os_x'
      expect(host.chef_client_binlink_dir).to eq('/usr/local/bin')
      expect(host.chef_client_binlink_path).to eq('/usr/local/bin/chef-client')
    end

    it 'uses Habitat\'s default /bin destination on Linux' do
      expect(host.chef_client_binlink_dir).to eq('/bin')
      expect(host.chef_client_binlink_path).to eq('/bin/chef-client')
    end
  end

  describe '#chef_client_hab_binary_path' do
    it 'returns nil when no version of the package is installed' do
      allow(host).to receive(:hab_pkg_dirs).with('chef/chef-infra-client').and_return([])
      expect(host.chef_client_hab_binary_path('chef/chef-infra-client')).to be_nil
    end

    it 'resolves to the newest installed version/release directory\'s bin/chef-client on Linux' do
      allow(host).to receive(:hab_pkg_dirs).with('chef/chef-infra-client').and_return(
        ['/hab/pkgs/chef/chef-infra-client/19.2.12/20260101090000',
         '/hab/pkgs/chef/chef-infra-client/19.3.15/20260601120000']
      )
      expect(host.chef_client_hab_binary_path('chef/chef-infra-client')).to eq(
        '/hab/pkgs/chef/chef-infra-client/19.3.15/20260601120000/bin/chef-client'
      )
    end

    it 'resolves to a .bat filename on Windows' do
      host.fake_windows = true
      allow(host).to receive(:hab_pkg_dirs).with('chef/chef-infra-client').and_return(
        ['C:/hab/pkgs/chef/chef-infra-client/19.3.15/20260601120000']
      )
      expect(host.chef_client_hab_binary_path('chef/chef-infra-client')).to eq(
        'C:/hab/pkgs/chef/chef-infra-client/19.3.15/20260601120000/bin/chef-client.bat'
      )
    end

    # Windows is the deliberate exception to "never the binlink": `hab pkg binlink`
    # writes a .bat shim whose CONTENTS name the versioned package path, and Chef
    # core's own chef_binary_path default resolves to that shim. Returning anything
    # else makes every scheduler resource report updated on every converge.
    it 'short-circuits to the C:\\hab\\bin shim on Windows when it names the resolved version' do
      host.fake_windows = true
      allow(host).to receive(:hab_pkg_dirs).with('chef/chef-infra-client').and_return(
        ['C:/hab/pkgs/chef/chef-infra-client/19.3.15/20260601120000']
      )
      allow(::File).to receive(:exist?).with('C:\hab\bin\chef-client.bat').and_return(true)
      allow(::File).to receive(:read).with('C:\hab\bin\chef-client.bat')
                                     .and_return('@echo off\nC:\hab\pkgs\chef\chef-infra-client\19.3.15\20260601120000\bin\chef-client.bat %*')

      expect(host.chef_client_hab_binary_path('chef/chef-infra-client')).to eq('C:\hab\bin\chef-client.bat')
    end

    # The shim pinning the version is the ENTIRE justification for using it. A shim
    # left behind by a previous install still names the old package directory, so
    # trusting it on sight (as Chef core's own helper does) would schedule the very
    # version this converge just replaced.
    it 'ignores a stale Windows shim that still names a previously installed version' do
      host.fake_windows = true
      allow(host).to receive(:hab_pkg_dirs).with('chef/chef-infra-client').and_return(
        ['C:/hab/pkgs/chef/chef-infra-client/19.2.12/20260101090000',
         'C:/hab/pkgs/chef/chef-infra-client/19.3.15/20260601120000']
      )
      allow(::File).to receive(:exist?).with('C:\hab\bin\chef-client.bat').and_return(true)
      allow(::File).to receive(:read).with('C:\hab\bin\chef-client.bat')
                                     .and_return('C:\hab\pkgs\chef\chef-infra-client\19.2.12\20260101090000\bin\chef-client.bat %*')

      expect(host.chef_client_hab_binary_path('chef/chef-infra-client')).to eq(
        'C:/hab/pkgs/chef/chef-infra-client/19.3.15/20260601120000/bin/chef-client.bat'
      )
    end

    # Same release, different version directory must not match on a substring alone.
    it 'matches the shim on the full origin/name/version/release ident' do
      host.fake_windows = true
      allow(host).to receive(:hab_pkg_dirs).with('chef/chef-infra-client').and_return(
        ['C:/hab/pkgs/chef/chef-infra-client/19.3.15/20260601120000']
      )
      allow(::File).to receive(:exist?).with('C:\hab\bin\chef-client.bat').and_return(true)
      allow(::File).to receive(:read).with('C:\hab\bin\chef-client.bat')
                                     .and_return('C:\hab\pkgs\chef\chef-infra-client\19.3.150\20260601120000\bin\chef-client.bat %*')

      expect(host.chef_client_hab_binary_path('chef/chef-infra-client')).to eq(
        'C:/hab/pkgs/chef/chef-infra-client/19.3.15/20260601120000/bin/chef-client.bat'
      )
    end

    it 'short-circuits to the shim on Windows when it names the explicitly pinned version' do
      host.fake_windows = true
      allow(host).to receive(:hab_pkg_dirs).with('chef/chef-infra-client').and_return(
        ['C:/hab/pkgs/chef/chef-infra-client/19.2.12/20260101090000',
         'C:/hab/pkgs/chef/chef-infra-client/19.3.15/20260601120000']
      )
      allow(::File).to receive(:exist?).with('C:\hab\bin\chef-client.bat').and_return(true)
      allow(::File).to receive(:read).with('C:\hab\bin\chef-client.bat')
                                     .and_return('C:\hab\pkgs\chef\chef-infra-client\19.2.12\20260101090000\bin\chef-client.bat %*')

      expect(host.chef_client_hab_binary_path('chef/chef-infra-client', '19.2.12')).to eq(
        'C:\hab\bin\chef-client.bat'
      )
    end

    it 'falls back to the versioned Habitat path on Windows when no shim exists yet' do
      host.fake_windows = true
      allow(::File).to receive(:exist?).with('C:\hab\bin\chef-client.bat').and_return(false)
      allow(host).to receive(:hab_pkg_dirs).with('chef/chef-infra-client').and_return(
        ['C:/hab/pkgs/chef/chef-infra-client/19.3.15/20260601120000']
      )
      expect(host.chef_client_hab_binary_path('chef/chef-infra-client')).to eq(
        'C:/hab/pkgs/chef/chef-infra-client/19.3.15/20260601120000/bin/chef-client.bat'
      )
    end

    it 'never short-circuits to the binlink on Linux, even when it exists' do
      allow(::File).to receive(:exist?).with('/bin/chef-client').and_return(true)
      allow(host).to receive(:hab_pkg_dirs).with('chef/chef-infra-client').and_return(
        ['/hab/pkgs/chef/chef-infra-client/19.3.15/20260601120000']
      )
      expect(host.chef_client_hab_binary_path('chef/chef-infra-client')).to eq(
        '/hab/pkgs/chef/chef-infra-client/19.3.15/20260601120000/bin/chef-client'
      )
    end

    it 'resolves to the pinned older version\'s directory when multiple versions are installed ' \
       'and an explicit version is given, even though a newer one exists on disk' do
      allow(host).to receive(:hab_pkg_dirs).with('chef/chef-infra-client').and_return(
        ['/hab/pkgs/chef/chef-infra-client/19.2.12/20260101090000',
         '/hab/pkgs/chef/chef-infra-client/19.3.15/20260601120000']
      )
      expect(host.chef_client_hab_binary_path('chef/chef-infra-client', '19.2.12')).to eq(
        '/hab/pkgs/chef/chef-infra-client/19.2.12/20260101090000/bin/chef-client'
      )
    end

    it 'falls back to the newest installed version when version is \'latest\'' do
      allow(host).to receive(:hab_pkg_dirs).with('chef/chef-infra-client').and_return(
        ['/hab/pkgs/chef/chef-infra-client/19.2.12/20260101090000',
         '/hab/pkgs/chef/chef-infra-client/19.3.15/20260601120000']
      )
      expect(host.chef_client_hab_binary_path('chef/chef-infra-client', 'latest')).to eq(
        '/hab/pkgs/chef/chef-infra-client/19.3.15/20260601120000/bin/chef-client'
      )
    end

    it 'returns nil when the pinned version is not installed' do
      allow(host).to receive(:hab_pkg_dirs).with('chef/chef-infra-client').and_return(
        ['/hab/pkgs/chef/chef-infra-client/19.3.15/20260601120000']
      )
      expect(host.chef_client_hab_binary_path('chef/chef-infra-client', '19.2.12')).to be_nil
    end
  end

  describe '#hab_pkg_dir_for' do
    let(:old_dir) { '/hab/pkgs/chef/chef-infra-client/19.2.12/20260101090000' }
    let(:mid_dir) { '/hab/pkgs/chef/chef-infra-client/19.3.15/20260301090000' }
    let(:new_dir) { '/hab/pkgs/chef/chef-infra-client/19.3.15/20260601120000' }

    before do
      allow(host).to receive(:hab_pkg_dirs).with('chef/chef-infra-client').and_return([old_dir, mid_dir, new_dir])
    end

    it 'returns the newest release overall without a version' do
      expect(host.hab_pkg_dir_for('chef/chef-infra-client')).to eq(new_dir)
    end

    it "returns the newest release overall for version 'latest'" do
      expect(host.hab_pkg_dir_for('chef/chef-infra-client', 'latest')).to eq(new_dir)
    end

    it 'returns the newest release of exactly the requested version' do
      expect(host.hab_pkg_dir_for('chef/chef-infra-client', '19.3.15')).to eq(new_dir)
    end

    it 'resolves a pinned older version rather than the newer release on disk' do
      expect(host.hab_pkg_dir_for('chef/chef-infra-client', '19.2.12')).to eq(old_dir)
    end

    it 'does not treat a version prefix as a match' do
      expect(host.hab_pkg_dir_for('chef/chef-infra-client', '19.3.1')).to be_nil
    end

    it 'returns nil when the version is not installed or nothing is' do
      expect(host.hab_pkg_dir_for('chef/chef-infra-client', '18.0.0')).to be_nil
      allow(host).to receive(:hab_pkg_dirs).with('chef/chef-infra-client').and_return([])
      expect(host.hab_pkg_dir_for('chef/chef-infra-client')).to be_nil
      expect(host.hab_pkg_dir_for('chef/chef-infra-client', '19.3.15')).to be_nil
    end
  end

  describe '#windows_machine_env' do
    let(:load_dir) { Dir.mktmpdir('win32-stub') }

    # A stand-in win32/registry so `require` succeeds off Windows; HKEY_LOCAL_MACHINE
    # is a double whose key yields `values`, or raises `error`.
    def stub_registry(values = {}, error: nil)
      FileUtils.mkdir_p(File.join(load_dir, 'win32'))
      File.write(File.join(load_dir, 'win32', 'registry.rb'), "# stub\n")
      $LOAD_PATH.unshift(load_dir)
      key = double('environment key')
      allow(key).to receive(:open) do |path, &blk|
        expect(path).to eq('SYSTEM\CurrentControlSet\Control\Session Manager\Environment')
        raise error if error

        blk.call(values)
      end
      stub_const('Win32::Registry::HKEY_LOCAL_MACHINE', key)
    end

    after do
      $LOAD_PATH.delete(load_dir)
      $LOADED_FEATURES.reject! { |f| f.start_with?(load_dir) }
      FileUtils.remove_entry(load_dir)
    end

    it 'returns the Machine value from the registry' do
      stub_registry({ 'FS_ROOT' => 'D:\\', 'path' => 'C:\\Windows' })
      expect(host.windows_machine_env('FS_ROOT')).to eq('D:\\')
      expect(host.windows_machine_env('path')).to eq('C:\\Windows')
    end

    it 'returns nil when the registry read raises, such as a missing value' do
      stub_registry(error: Errno::ENOENT)
      expect(host.windows_machine_env('FS_ROOT')).to be_nil
    end

    it 'returns nil, not a LoadError, when win32/registry cannot be loaded' do
      expect { expect(host.windows_machine_env('FS_ROOT')).to be_nil }.to_not raise_error
    end

    it 'backs windows_machine_fs_root' do
      stub_registry({ 'FS_ROOT' => 'E:\\' })
      expect(host.windows_machine_fs_root).to eq('E:\\')
    end
  end

  describe '#windows_binlink_targets?' do
    let(:tmp) { Dir.mktmpdir('shim-spec') }
    let(:shim) { File.join(tmp, 'chef-client.bat') }
    let(:target) { 'C:/hab/pkgs/chef/chef-infra-client/19.3.15/20260601120000' }

    after { FileUtils.remove_entry(tmp) }

    def write_shim(text)
      File.write(shim, text)
    end

    it 'is true when the shim names the target release with backslashes' do
      write_shim('@"C:\\hab\\pkgs\\chef\\chef-infra-client\\19.3.15\\20260601120000\\bin\\chef-client.bat" %*')
      expect(host.windows_binlink_targets?(shim, target)).to be true
    end

    it 'normalizes separators, so a forward-slash shim matches too' do
      write_shim('@"C:/hab/pkgs/chef/chef-infra-client/19.3.15/20260601120000/bin/chef-client.bat" %*')
      expect(host.windows_binlink_targets?(shim, target)).to be true
    end

    it 'ignores the drive and root prefix' do
      write_shim('@"D:\\data\\hab\\pkgs\\chef\\chef-infra-client\\19.3.15\\20260601120000\\bin\\chef-client.bat" %*')
      expect(host.windows_binlink_targets?(shim, target)).to be true
    end

    it 'does not let 19.3.15 match a shim naming 19.3.150' do
      write_shim('@"C:\\hab\\pkgs\\chef\\chef-infra-client\\19.3.150\\20260601120000\\bin\\chef-client.bat" %*')
      expect(host.windows_binlink_targets?(shim, target)).to be false
    end

    it 'does not match another release of the same version' do
      write_shim('@"C:\\hab\\pkgs\\chef\\chef-infra-client\\19.3.15\\20260101000000\\bin\\chef-client.bat" %*')
      expect(host.windows_binlink_targets?(shim, target)).to be false
    end

    it 'does not match a release with an extra trailing character' do
      write_shim('@"C:\\hab\\pkgs\\chef\\chef-infra-client\\19.3.15\\202606011200001\\bin\\chef-client.bat" %*')
      expect(host.windows_binlink_targets?(shim, target)).to be false
    end

    it 'does not match an origin that merely ends with the same text' do
      write_shim('@"C:\\hab\\pkgs\\xchef\\chef-infra-client\\19.3.15\\20260601120000\\bin\\chef-client.bat" %*')
      expect(host.windows_binlink_targets?(shim, target)).to be false
    end

    it 'is false when the shim does not exist or there is no target' do
      expect(host.windows_binlink_targets?(shim, target)).to be false
      write_shim('anything')
      expect(host.windows_binlink_targets?(shim, nil)).to be false
    end
  end

  describe '#regular_ident?' do
    it 'accepts only a regular file, not a symlink, directory or missing path' do
      Dir.mktmpdir do |dir|
        real = File.join(dir, 'IDENT')
        File.write(real, 'chef/chef-infra-client/19.4.61/1')
        link = File.join(dir, 'IDENT-link')
        File.symlink(real, link)
        dangling = File.join(dir, 'IDENT-dangling')
        File.symlink(File.join(dir, 'nope'), dangling)
        sub = File.join(dir, 'IDENT-dir')
        Dir.mkdir(sub)
        expect(host.regular_ident?(real)).to be true
        expect(host.regular_ident?(link)).to be false
        expect(host.regular_ident?(dangling)).to be false
        expect(host.regular_ident?(sub)).to be false
        expect(host.regular_ident?(File.join(dir, 'missing'))).to be false
      end
    end
  end

  describe '#hab_pkg_dirs' do
    it 'ignores release directories without an IDENT file (partial or failed unpack)' do
      root = '/hab/pkgs/chef/chef-infra-client'
      good = "#{root}/19.4.56/20261001000000"
      partial = "#{root}/19.4.61/20261101000000"
      allow(::File).to receive(:directory?).and_call_original
      [root, good, partial].each { |d| allow(::File).to receive(:directory?).with(d).and_return(true) }
      allow(::Dir).to receive(:glob).with("#{root}/*/*").and_return([partial, good])
      allow(::File).to receive(:file?).and_call_original
      allow(::File).to receive(:file?).with("#{good}/IDENT").and_return(true)
      allow(::File).to receive(:file?).with("#{partial}/IDENT").and_return(false)

      expect(host.hab_pkg_dirs('chef/chef-infra-client')).to eq([good])
    end

    it 'ignores a release whose IDENT is a symlink' do
      Dir.mktmpdir do |dir|
        allow(host).to receive(:hab_pkg_root).and_return(dir)
        good = File.join(dir, '19.4.56', '1')
        linked = File.join(dir, '19.4.61', '2')
        [good, linked].each { |d| FileUtils.mkdir_p(d) }
        File.write(File.join(good, 'IDENT'), 'x')
        File.symlink(File.join(good, 'IDENT'), File.join(linked, 'IDENT'))
        expect(host.hab_pkg_dirs('chef/chef-infra-client')).to eq([good])
      end
    end

    it 'returns an empty array when the package root does not exist' do
      allow(::File).to receive(:directory?).with('/hab/pkgs/chef/chef-infra-client').and_return(false)
      expect(host.hab_pkg_dirs('chef/chef-infra-client')).to eq([])
    end

    it 'sorts installed version/release directories oldest-first' do
      root = '/hab/pkgs/chef/chef-infra-client'
      allow(::File).to receive(:directory?).and_call_original
      allow(::File).to receive(:directory?).with(root).and_return(true)
      unsorted = ["#{root}/19.3.15/20260601120000", "#{root}/19.2.12/20260101090000"]
      allow(::Dir).to receive(:glob).with("#{root}/*/*").and_return(unsorted)
      allow(::File).to receive(:directory?).with(unsorted.first).and_return(true)
      allow(::File).to receive(:directory?).with(unsorted.last).and_return(true)
      allow(::File).to receive(:file?).and_call_original
      unsorted.each { |d| allow(::File).to receive(:file?).with("#{d}/IDENT").and_return(true) }

      expect(host.hab_pkg_dirs('chef/chef-infra-client')).to eq(
        ["#{root}/19.2.12/20260101090000", "#{root}/19.3.15/20260601120000"]
      )
    end
  end

  # Release order is VERSION first, then release, matching `hab pkg list`
  # (habitat_core's PackageIdent::by_parts_cmp / version_sort). Fixtures are real
  # directory trees so the whole path through hab_pkg_dirs is exercised, and every
  # case where version order and release-timestamp order disagree uses a timestamp
  # that would put the wrong release last under timestamp-only sorting.
  describe '#hab_pkg_dirs ordering' do
    let(:pkg) { 'chef/chef-infra-client' }
    let(:tmp) { Dir.mktmpdir('hab-order') }

    before { allow(host).to receive(:hab_pkg_root).with(pkg).and_return(tmp) }

    after { FileUtils.remove_entry(tmp) }

    # Creates VERSION/RELEASE dirs (with a regular IDENT) and returns the listing as
    # 'VERSION/RELEASE' strings, so assertions read as idents rather than temp paths.
    def listing(*keys)
      keys.each do |key|
        FileUtils.mkdir_p(File.join(tmp, key))
        File.write(File.join(tmp, key, 'IDENT'), "#{pkg}/#{key}\n")
      end
      host.hab_pkg_dirs(pkg).map { |d| d.delete_prefix("#{tmp}/") }
    end

    it 'puts the higher version last even when a lower version has a newer release timestamp' do
      expect(listing('19.4.46/20261220000000', '19.4.46.1/20261210084600'))
        .to eq(['19.4.46/20261220000000', '19.4.46.1/20261210084600'])
    end

    it 'is independent of directory enumeration order' do
      allow(::Dir).to receive(:glob).and_wrap_original { |m, *args| m.call(*args).reverse }
      expect(listing('19.4.46/20261220000000', '19.4.46.1/20261210084600', '19.4.45/20261001000000'))
        .to eq(['19.4.45/20261001000000', '19.4.46/20261220000000', '19.4.46.1/20261210084600'])
    end

    it 'compares version segments numerically, not as text' do
      expect(listing('19.4.9/20261201000000', '19.10.0/20260101000000', '19.4.10/20260601000000'))
        .to eq(['19.4.9/20261201000000', '19.4.10/20260601000000', '19.10.0/20260101000000'])
    end

    it 'orders a 3-segment version below the same version with a 4th segment' do
      expect(listing('19.4.46.1/20260101000000', '19.4.46/20261231000000'))
        .to eq(['19.4.46/20261231000000', '19.4.46.1/20260101000000'])
    end

    it 'treats missing trailing segments as zero and falls back to the release' do
      allow(::Dir).to receive(:glob).and_wrap_original { |m, *args| m.call(*args).reverse }
      expect(listing('19.4.46.0/20260101000000', '19.4.46/20260201000000'))
        .to eq(['19.4.46.0/20260101000000', '19.4.46/20260201000000'])
    end

    it 'breaks a tie within the same version by release, whatever the enumeration order' do
      allow(::Dir).to receive(:glob).and_wrap_original { |m, *args| m.call(*args).reverse }
      expect(listing('19.4.46.1/20261210085019', '19.4.46.1/20261101000000'))
        .to eq(['19.4.46.1/20261101000000', '19.4.46.1/20261210085019'])
    end

    it 'ranks a prerelease extension below the plain version and orders extensions as text' do
      expect(listing('1.0.0/20260101000000', '1.0.0-beta1/20260201000000', '1.0.0-alpha1000/20260301000000', '1.0.0-alpha2/20260401000000'))
        .to eq(['1.0.0-alpha1000/20260301000000', '1.0.0-alpha2/20260401000000',
                '1.0.0-beta1/20260201000000', '1.0.0/20260101000000'])
    end

    it 'compares the numeric part before the extension' do
      expect(listing('3.2.0-rc.0/20260101000000', '2.1.1/20260201000000', '2.1.1-alpha2/20260301000000'))
        .to eq(['2.1.1-alpha2/20260301000000', '2.1.1/20260201000000', '3.2.0-rc.0/20260101000000'])
    end

    it 'never raises on a malformed version directory and sorts it below every valid version' do
      keys = ['garbage/20261231000000', '19..4/20261231000000', '-/20261231000000', '19.4.46/20260101000000',
              '19.4.46.1/20260102000000']
      result = nil
      expect { result = listing(*keys) }.to_not raise_error
      expect(result.last(2)).to eq(['19.4.46/20260101000000', '19.4.46.1/20260102000000'])
      expect(result.first(3)).to contain_exactly('garbage/20261231000000', '19..4/20261231000000', '-/20261231000000')
    end

    it 'keeps a lone malformed directory rather than failing' do
      expect(listing('garbage/20260101000000')).to eq(['garbage/20260101000000'])
    end

    it 'still lists only releases holding a regular IDENT' do
      FileUtils.mkdir_p(File.join(tmp, '19.4.99/20261231000000'))
      expect(listing('19.4.46.1/20260101000000')).to eq(['19.4.46.1/20260101000000'])
    end
  end

  # The scheduler path: chef_client_hab_binary_path resolves through hab_pkg_dir_for,
  # so it must follow the same version-then-release order. Real tree, inverted timestamps.
  describe '#chef_client_hab_binary_path with inverted release timestamps' do
    let(:pkg) { 'chef/chef-infra-client' }
    let(:tmp) { Dir.mktmpdir('hab-sched') }

    before do
      allow(host).to receive(:hab_pkg_root).with(pkg).and_return(tmp)
      ['19.4.46/20261220000000', '19.4.46/20261101000000', '19.4.46.1/20261210084600'].each do |key|
        FileUtils.mkdir_p(File.join(tmp, key))
        File.write(File.join(tmp, key, 'IDENT'), "#{pkg}/#{key}\n")
      end
    end

    after { FileUtils.remove_entry(tmp) }

    it "resolves 'latest' to the highest version, not the newest timestamp" do
      expect(host.chef_client_hab_binary_path(pkg, 'latest')).to eq("#{tmp}/19.4.46.1/20261210084600/bin/chef-client")
      expect(host.chef_client_hab_binary_path(pkg)).to eq("#{tmp}/19.4.46.1/20261210084600/bin/chef-client")
    end

    it 'resolves an explicit pin to the newest release of exactly that version' do
      expect(host.chef_client_hab_binary_path(pkg, '19.4.46')).to eq("#{tmp}/19.4.46/20261220000000/bin/chef-client")
      expect(host.chef_client_hab_binary_path(pkg, '19.4.46.1')).to eq("#{tmp}/19.4.46.1/20261210084600/bin/chef-client")
    end
  end

  describe '#native_version_installed?' do
    it 'is true only when the native package records exactly that version' do
      allow(host).to receive(:current_native_version).with('chef-ice').and_return('19.4.61')
      expect(host.native_version_installed?('chef-ice', '19.4.61')).to be true
      expect(host.native_version_installed?('chef-ice', '19.4.62')).to be false
    end

    it 'is false when the package is not installed or the version is unknown' do
      allow(host).to receive(:current_native_version).with('chef-ice').and_return(nil)
      expect(host.native_version_installed?('chef-ice', '19.4.61')).to be false
      expect(host.native_version_installed?('chef-ice', nil)).to be false
    end
  end

  describe '#running_under_omnibus? / #running_under_hab? / #running_hab_ident' do
    it 'recognizes a Linux omnibus install' do
      allow(host).to receive(:running_chef_root).and_return('/opt/chef')
      expect(host.running_under_omnibus?).to be true
      expect(host.running_under_hab?).to be false
      expect(host.running_hab_ident).to be_nil
    end

    it 'recognizes a Windows omnibus install regardless of slash direction' do
      host.fake_windows = true
      allow(host).to receive(:running_chef_root).and_return('C:\opscode\chef')
      expect(host.running_under_omnibus?).to be true
    end

    it 'recognizes a Habitat install and extracts the running ident' do
      allow(host).to receive(:running_chef_root)
        .and_return('/hab/pkgs/chef/chef-infra-client/19.3.15/20260601120000')
      expect(host.running_under_hab?).to be true
      expect(host.running_under_omnibus?).to be false
      expect(host.running_hab_ident).to eq('chef/chef-infra-client/19.3.15/20260601120000')
    end

    # running_hab_ident normalizes separators, so running_under_hab? -- which now
    # guards it -- has to agree on a backslashed path rather than reporting false.
    it 'recognizes a Habitat install regardless of slash direction' do
      host.fake_windows = true
      allow(host).to receive(:running_chef_root)
        .and_return('C:\hab\pkgs\chef\chef-infra-client\19.3.15\20260601120000')
      expect(host.running_under_hab?).to be true
      expect(host.running_hab_ident).to eq('chef/chef-infra-client/19.3.15/20260601120000')
    end

    context 'on macOS' do
      before { host.fake_platform = 'mac_os_x' }

      it 'recognizes the omnibus install under /opt/chef' do
        allow(host).to receive(:running_chef_root).and_return('/opt/chef')
        expect(host.running_under_omnibus?).to be true
        expect(host.running_under_hab?).to be false
      end

      it 'recognizes the Habitat install under /opt/hab and extracts the running ident' do
        allow(host).to receive(:running_chef_root)
          .and_return('/opt/hab/pkgs/chef/chef-infra-client/19.4.46.1/20261210085019')
        expect(host.running_under_omnibus?).to be false
        expect(host.running_under_hab?).to be true
        expect(host.running_hab_ident).to eq('chef/chef-infra-client/19.4.46.1/20261210085019')
      end
    end
  end

  describe 'macOS Habitat binary and receipts' do
    before { host.fake_platform = 'mac_os_x' }

    it 'finds hab at /opt/hab/bin/hab, the macOS equivalent of /hab/bin/hab' do
      allow(::File).to receive(:executable?).and_return(false)
      allow(::File).to receive(:executable?).with('/opt/hab/bin/hab').and_return(true)
      expect(host.hab_binary).to eq('/opt/hab/bin/hab')
    end

    it 'returns nil when no candidate is executable' do
      allow(::File).to receive(:executable?).and_return(false)
      expect(host.hab_binary).to be_nil
    end

    it 'pins the pkgutil receipt ids per native package' do
      expect(ChefClientUpdaterEnterprise::Helpers::MACOS_PKG_RECEIPTS).to eq(
        'chef-ice' => %w(io.chef.chef-ice.core),
        'chef' => %w(com.getchef.pkg.chef com.chef.chef)
      )
      expect(host.macos_pkg_receipts('other')).to eq(['com.chef.other'])
    end
  end

  # Regression coverage for the Windows "'msiexec' is not recognized as an
  # internal or external command" failure (see resources/install.rb's windows?
  # branch): accounts that have never interactively logged on — CI's
  # `net user /add` test user driven over WinRM being the canonical case — can
  # expose a PATH containing literal `%SystemRoot%` tokens, or one missing the
  # Windows system directories entirely. Mixlib::ShellOut does a literal
  # PATH-directory search with no `%` expansion, so both break every bare-name
  # OS executable, msiexec included.
  describe '#repair_windows_path!' do
    let(:system_dirs) do
      [
        'C:\Windows\System32',
        'C:\Windows',
        'C:\Windows\System32\Wbem',
        'C:\Windows\System32\WindowsPowerShell\v1.0',
      ]
    end

    around do |example|
      original_path = ENV.fetch('PATH', nil)
      original_system_root = ENV.fetch('SystemRoot', nil)
      ENV['SystemRoot'] = 'C:\Windows'
      example.run
    ensure
      ENV['PATH'] = original_path
      if original_system_root.nil?
        ENV.delete('SystemRoot')
      else
        ENV['SystemRoot'] = original_system_root
      end
    end

    before { host.fake_windows = true }

    it 'expands literal %VAR% tokens' do
      ENV['PATH'] = 'C:\Users\test\bin;%SystemRoot%\System32'
      host.repair_windows_path!

      expect(ENV.fetch('PATH')).to start_with('C:\Users\test\bin;C:\Windows\System32')
      expect(ENV.fetch('PATH')).not_to include('%')
    end

    it 'appends the system directories when PATH omits them entirely' do
      ENV['PATH'] = 'C:\Users\test\bin'
      host.repair_windows_path!

      expect(ENV.fetch('PATH').split(';')).to eq(['C:\Users\test\bin'] + system_dirs)
    end

    it 'is a no-op when the system directories are already present in any casing' do
      already = 'c:\windows\system32;C:\Windows;C:\Windows\System32\Wbem;' \
                'C:\Windows\System32\WindowsPowerShell\v1.0'
      ENV['PATH'] = already
      host.repair_windows_path!

      expect(ENV.fetch('PATH')).to eq(already)
    end

    it 'never emits an empty PATH entry when PATH starts out empty' do
      ENV['PATH'] = ''
      host.repair_windows_path!

      expect(ENV.fetch('PATH').split(';')).to eq(system_dirs)
    end

    it 'leaves PATH untouched on non-Windows platforms' do
      host.fake_windows = false
      ENV['PATH'] = '/usr/bin:/bin'
      host.repair_windows_path!

      expect(ENV.fetch('PATH')).to eq('/usr/bin:/bin')
    end
  end

  # The package type is derived from the artifact URL rather than guessed from the
  # node's platform, so the locally-staged filename can never disagree with the file
  # actually fetched. See AGENTS.md "Package Type Comes From the Download URL".
  describe '#package_extension_from_url' do
    it 'derives the extension from a Commercial Download API /files URL' do
      expect(
        host.package_extension_from_url(
          'https://chefdownload-commercial.chef.io/files/stable/chef-ice/19.3.15/' \
          'el/9/chef-ice-19.3.15-1.el9.x86_64.rpm'
        )
      ).to eq('rpm')
    end

    it 'ignores a query string so presigned and license-bearing URLs still resolve' do
      expect(
        host.package_extension_from_url(
          'https://example.invalid/chef-ice_19.3.15-1_amd64.deb?license_id=free-abc&X-Amz-Signature=xyz'
        )
      ).to eq('deb')
    end

    it 'is case insensitive so an uppercased filename still resolves' do
      expect(host.package_extension_from_url('https://example.invalid/chef-ice-19.3.15-1.X86_64.MSI')).to eq('msi')
    end

    %w(rpm deb msi dmg pkg).each do |ext|
      it "recognizes .#{ext}" do
        expect(host.package_extension_from_url("https://example.invalid/chef-ice.#{ext}")).to eq(ext)
      end
    end

    # The API only returns a handler URL like this when `direct=true` is missing.
    # Its response body is not the package, so its advertised sha256 would not match
    # what is actually fetched — returning nil is what lets install.rb reject it.
    it 'returns nil for an API /download handler URL with no filename' do
      expect(
        host.package_extension_from_url('https://chefdownload-commercial.chef.io/stable/chef-ice/download?p=el')
      ).to be_nil
    end

    it 'returns nil for an unknown extension' do
      expect(host.package_extension_from_url('https://example.invalid/chef-ice-19.3.15.tar.gz')).to be_nil
    end

    it 'returns nil rather than raising on an unparseable URL' do
      expect(host.package_extension_from_url('http://exa mple.invalid/chef-ice.rpm')).to be_nil
    end

    it 'returns nil for nil' do
      expect(host.package_extension_from_url(nil)).to be_nil
    end
  end

  # The Commercial Download API replaced the mixlib-install gem (see AGENTS.md
  # "Commercial Download API"). These specs pin the two behaviors that silently
  # regress if the request is built wrong: `direct=true` (without it the API hands
  # back a /download handler URL with no package extension, and resources/install.rb
  # cannot derive a package type from it) and license-key scrubbing on every error path.
  describe '#commercial_artifact_metadata' do
    let(:license_key) { 'free-deadbeef-0000-1111-2222-333344445555-9999' }
    let(:body) do
      {
        'sha1' => 'c6d4bc39880e5725d8e73104d9414c567eec1457',
        'sha256' => 'fe004919ddbf171947c6a59d9bd5d516a61ff30e64cf6e4ddd95521b90cc80af',
        'url' => 'https://chefdownload-commercial.chef.io/files/stable/chef-ice/19.3.15/' \
                 "linux/x86_64/rpm/chef-ice-19.3.15-1.amzn2.x86_64.rpm?license_id=#{license_key}",
        'version' => '19.3.15',
      }.to_json
    end

    def metadata(**overrides)
      host.commercial_artifact_metadata(**{
        product: 'chef-ice',
        version: '19.3.15',
        channel: :stable,
        license_key: license_key,
        platform: 'el',
        platform_version: '9',
        architecture: 'x86_64',
      }.merge(overrides))
    end

    it 'requests the metadata endpoint with direct=true and every lookup parameter' do
      requested = nil
      allow(host).to receive(:commercial_api_get) { |path, _key|
        requested = path
        body
      }

      metadata

      expect(requested).to start_with('/stable/chef-ice/metadata?')
      query = URI.decode_www_form(URI.parse(requested).query).to_h
      expect(query).to include(
        'p' => 'el', 'pv' => '9', 'm' => 'x86_64', 'v' => '19.3.15',
        'license_id' => license_key, 'direct' => 'true'
      )
    end

    # `pm` is optional: omnitruck-service derives the package format from `p`.
    # Sending a locally-guessed value could only ever disagree with the platform
    # the API is already being told about.
    it 'does not send a pm package-manager parameter' do
      requested = nil
      allow(host).to receive(:commercial_api_get) { |path, _key|
        requested = path
        body
      }

      metadata

      expect(URI.decode_www_form(URI.parse(requested).query).to_h).not_to have_key('pm')
    end

    it 'returns a /files URL ending in the package filename so the sha256 is verifiable' do
      allow(host).to receive(:commercial_api_get).and_return(body)

      result = metadata
      expect(URI.parse(result['url']).path).to end_with('.rpm')
      expect(result['sha256']).to eq('fe004919ddbf171947c6a59d9bd5d516a61ff30e64cf6e4ddd95521b90cc80af')
      expect(result['version']).to eq('19.3.15')
    end

    it 'raises without leaking the license key when the response is not JSON' do
      allow(host).to receive(:commercial_api_get).and_return("<html>#{license_key}</html>")

      expect { metadata }.to raise_error(/unparseable response/) { |e|
        expect(e.message).not_to include(license_key)
      }
    end

    it 'raises without leaking the license key when required fields are missing' do
      allow(host).to receive(:commercial_api_get)
        .and_return({ 'version' => '19.3.15', 'license_id' => license_key }.to_json)

      expect { metadata }.to raise_error(/missing url, sha256/) { |e|
        expect(e.message).not_to include(license_key)
      }
    end
  end

  describe '#commercial_api_get' do
    let(:license_key) { 'free-deadbeef-0000-1111-2222-333344445555-9999' }
    let(:path) { "/stable/chef-ice/metadata?license_id=#{license_key}" }

    it 'redacts the license key from SSL validation errors' do
      require 'chef/http/simple'
      http = instance_double(Chef::HTTP::Simple)
      allow(Chef::HTTP::Simple).to receive(:new).and_return(http)
      allow(http).to receive(:get)
        .and_raise(OpenSSL::SSL::SSLError, "failed to connect to https://example.invalid#{path}")

      expect { host.commercial_api_get(path, license_key) }
        .to raise_error(OpenSSL::SSL::SSLError) { |error|
          expect(error.message).to include('REDACTED')
          expect(error.message).not_to include(license_key)
        }
    end
  end

  describe '#hab_pkg_dependents' do
    let(:tmp) { Dir.mktmpdir('hab-pkgs') }
    let(:ident) { 'chef/chef-infra-client/19.4.46/20261016182430' }

    def make_pkg(pkg_ident, files = {}, ident_file: true)
      dir = File.join(tmp, 'pkgs', pkg_ident)
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, 'IDENT'), pkg_ident) if ident_file
      files.each { |name, content| File.write(File.join(dir, name), content) }
    end

    before do
      allow(host).to receive(:hab_pkg_root) { |pkg| File.join(tmp, 'pkgs', pkg) }
      make_pkg(ident)
    end

    after { FileUtils.remove_entry(tmp) }

    it 'is empty when nothing depends on the release' do
      make_pkg('core/other/1.0.0/20260101000000', { 'DEPS' => "core/zlib/1.3/20260101000000\n" })
      expect(host.hab_pkg_dependents('chef/chef-infra-client', ident)).to eq([])
    end

    it 'finds a package listing the release in DEPS' do
      make_pkg('chef/chef-workstation/25.1.1/20261016200000', { 'DEPS' => "#{ident}\n" })
      expect(host.hab_pkg_dependents('chef/chef-infra-client', ident)).to eq(['chef/chef-workstation/25.1.1/20261016200000'])
    end

    it 'finds a package listing the release only in TDEPS, tolerating CRLF' do
      make_pkg('chef/chef-workstation/25.1.1/20261016200000', { 'TDEPS' => "core/a/1/2\r\n#{ident}\r\n" })
      expect(host.hab_pkg_dependents('chef/chef-infra-client', ident)).to eq(['chef/chef-workstation/25.1.1/20261016200000'])
    end

    it 'does not match a different release of the same package' do
      make_pkg('chef/chef-workstation/25.1.1/20261016200000', { 'DEPS' => "chef/chef-infra-client/19.4.46/20260000000000\n" })
      expect(host.hab_pkg_dependents('chef/chef-infra-client', ident)).to eq([])
    end

    it 'ignores directories without a regular IDENT' do
      make_pkg('chef/chef-workstation/25.1.1/20261016200000', { 'DEPS' => "#{ident}\n" }, ident_file: false)
      expect(host.hab_pkg_dependents('chef/chef-infra-client', ident)).to eq([])
    end
  end

  describe '#scrub_license_key' do
    it 'redacts the key anywhere it appears' do
      expect(host.scrub_license_key('a=key&b=key', 'key')).to eq('a=REDACTED&b=REDACTED')
    end

    it 'redacts the URL-encoded form of the key' do
      expect(host.scrub_license_key('license_id=a%2Bb', 'a+b')).to eq('license_id=REDACTED')
    end

    it 'passes the text through when no key is set' do
      expect(host.scrub_license_key('no key here', nil)).to eq('no key here')
      expect(host.scrub_license_key('no key here', '')).to eq('no key here')
    end
  end

  describe '#windows_msi_package_name' do
    def stub_ps(stdout:, exitstatus: 0)
      cmd = instance_double(Mixlib::ShellOut, run_command: nil, stdout: stdout, exitstatus: exitstatus)
      allow(Mixlib::ShellOut).to receive(:new).and_return(cmd)
    end

    it 'returns nil without shelling out off Windows or without a version' do
      expect(Mixlib::ShellOut).not_to receive(:new)
      expect(host.windows_msi_package_name('chef-ice', '19.4.61')).to be_nil
      host.fake_windows = true
      expect(host.windows_msi_package_name('chef-ice', nil)).to be_nil
    end

    context 'on Windows' do
      before { host.fake_windows = true }

      it 'returns the recorded package name' do
        stub_ps(stdout: "chef-ice-19.4.61-1_x64.msi\r\n")
        expect(host.windows_msi_package_name('chef-ice', '19.4.61')).to eq('chef-ice-19.4.61-1_x64.msi')
      end

      it 'returns nil when there is not exactly one matching product' do
        stub_ps(stdout: '', exitstatus: 1)
        expect(host.windows_msi_package_name('chef-ice', '19.4.61')).to be_nil
      end

      it 'rejects names that are not a bare .msi file name' do
        ['', 'chef-ice.exe', 'C:\\x\\chef-ice.msi', '../chef-ice.msi'].each do |out|
          stub_ps(stdout: out)
          expect(host.windows_msi_package_name('chef-ice', '19.4.61')).to be_nil
        end
      end

      it 'matches the exact version and escapes quotes in the query' do
        stub_ps(stdout: 'x.msi')
        host.windows_msi_package_name("chef'ice", '19.4.61')
        expect(Mixlib::ShellOut).to have_received(:new) do |argv, **|
          expect(argv.last).to include("DisplayVersion -eq '19.4.61'", "Escape('chef''ice')")
        end
      end
    end
  end

  describe '#mount_point?' do
    let(:path) { '/opt/chef' }

    def stub_dev(path, dev)
      allow(::File).to receive(:stat).with(path).and_return(double(dev: dev))
    end

    it 'is false when the path is not a directory' do
      allow(::File).to receive(:directory?).with(path).and_return(false)
      expect(::File).not_to receive(:stat)
      expect(host.mount_point?(path)).to be false
    end

    it 'is false when the path is on its parent filesystem' do
      allow(::File).to receive(:directory?).with(path).and_return(true)
      stub_dev(path, 1)
      stub_dev('/opt', 1)
      expect(host.mount_point?(path)).to be false
    end

    it 'is true when a separate filesystem is mounted at the path' do
      allow(::File).to receive(:directory?).with(path).and_return(true)
      stub_dev(path, 2)
      stub_dev('/opt', 1)
      expect(host.mount_point?(path)).to be true
    end
  end
end
