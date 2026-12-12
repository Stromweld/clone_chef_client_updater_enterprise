# frozen_string_literal: true
#
# Cookbook:: chef_client_updater_enterprise
# Library:: helpers
#
# Copyright:: 2026, Corey Hemminger
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

require 'mixlib/shellout'
require 'rbconfig'
require 'json'
require 'uri'
require 'socket'
require 'timeout'
require 'tmpdir'
require 'rexml/document'
require 'openssl'

module ChefClientUpdaterEnterprise
  module Helpers
    # Base URL of Chef's Commercial Download API (https://docs.chef.io/download/commercial/).
    COMMERCIAL_DOWNLOAD_HOST = 'https://chefdownload-commercial.chef.io'

    # Ohai platform names that omnitruck-service does NOT recognize, mapped to the
    # closest name it does. See #download_api_platform_info for why this is the
    # only remapping the cookbook needs.
    DOWNLOAD_API_PLATFORM_ALIASES = {
      'almalinux' => 'el',
      'oracle' => 'el',
      'oracleserver' => 'el',
      'scientific' => 'el',
      'xenserver' => 'el',
      'opensuse' => 'sles',
    }.freeze

    # Package file extensions this cookbook knows how to install. Used to derive the
    # local staging filename from a download URL; a URL whose path ends in none of
    # these (e.g. the API's `/download` handler URL) is rejected by install.
    PACKAGE_EXTENSIONS = %w(rpm deb msi dmg pkg).freeze

    # Transient failures worth retrying when talking to the Download API.
    COMMERCIAL_RETRYABLE_ERRORS = [
      Errno::ECONNREFUSED,
      Errno::ECONNRESET,
      Errno::EHOSTUNREACH,
      Errno::ETIMEDOUT,
      SocketError,
      Timeout::Error,
    ].freeze

    # Settings file read (parsed, never sourced) and then deleted by the chef-ice
    # rpm/deb/dmg post-install script. Must be root-owned and not group/world writable.
    CHEF_ENV_FILE = '/tmp/chef_env'

    # macOS pkgutil receipt ids per native package name. Receipt ids are not derived
    # from the package name: chef-ice's DMG registers `io.chef.chef-ice.core`
    # (build-infra-dmg.sh --identifier) and omnibus Chef registers
    # `com.getchef.pkg.chef` (`com.chef.chef` kept as a legacy fallback).
    MACOS_PKG_RECEIPTS = {
      'chef-ice' => %w(io.chef.chef-ice.core),
      'chef' => %w(com.getchef.pkg.chef com.chef.chef),
    }.freeze

    # Receipt ids to try for a native package name on macOS.
    def macos_pkg_receipts(pkg_name)
      MACOS_PKG_RECEIPTS.fetch(pkg_name) { ["com.chef.#{pkg_name}"] }
    end

    # Symlinks directly in `dir` that point into `omnibus_dir`. The macOS omnibus
    # pkg links its binaries into /usr/local/bin and nothing removes them when the
    # package is forgotten, so they dangle once /opt/chef is deleted.
    def legacy_omnibus_symlinks(dir, omnibus_dir)
      return [] unless ::File.directory?(dir)

      prefix = "#{omnibus_dir}/"
      ::Dir.children(dir).sort.map { |entry| ::File.join(dir, entry) }.select do |path|
        ::File.symlink?(path) && ::File.readlink(path).start_with?(prefix)
      end
    end

    # Reads chef-ice's concrete version from PackageInfo inside a downloaded DMG.
    # Only the package metadata is expanded; the payload is never installed.
    def macos_dmg_package_version(dmg_path)
      ::Dir.mktmpdir('chef-ice-package-') do |tmpdir|
        mountpoint = ::File.join(tmpdir, 'mount')
        expanded = ::File.join(tmpdir, 'expanded')
        ::Dir.mkdir(mountpoint)
        attached = false
        begin
          shell_out_macos_package!('/usr/bin/hdiutil', 'attach', dmg_path,
                                   '-nobrowse', '-readonly', '-mountpoint', mountpoint)
          attached = true

          packages = ::Dir.glob(::File.join(mountpoint, '*.pkg'))
          unless packages.one?
            raise Chef::Exceptions::ValidationFailed,
                  'chef_client_updater_enterprise_install: the macOS DMG must contain exactly one .pkg.'
          end

          shell_out_macos_package!('/usr/sbin/pkgutil', '--expand', packages.first, expanded)
          package_infos = ::Dir.glob(::File.join(expanded, '**', 'PackageInfo'))
          versions = package_infos.filter_map do |path|
            info = REXML::Document.new(::File.read(path)).root
            info.attributes['version'] if info.name == 'pkg-info' && info.attributes['identifier'] == 'io.chef.chef-ice.core'
          end.uniq

          unless versions.one?
            raise Chef::Exceptions::ValidationFailed,
                  'chef_client_updater_enterprise_install: could not find a unique chef-ice version in the macOS DMG PackageInfo.'
          end

          versions.first
        ensure
          shell_out_macos_package!('/usr/bin/hdiutil', 'detach', mountpoint) if attached
        end
      end
    end

    def shell_out_macos_package!(*command)
      shellout = Mixlib::ShellOut.new(*command, timeout: 120)
      shellout.run_command
      shellout.error!
    end

    # Returns the full path to the hab binary, or nil if not found.
    def hab_binary
      if windows?
        ['chef/hab', 'core/hab'].each do |pkg|
          dir = hab_pkg_dirs(pkg).last
          next unless dir

          candidate = ::File.join(dir, 'bin', 'hab.exe')
          return candidate if ::File.executable?(candidate)
        end
        return
      end

      # /opt/hab/bin/hab is the macOS equivalent of /hab/bin/hab (the root volume is read-only).
      candidates = ['/hab/bin/hab', '/opt/hab/bin/hab', '/bin/hab', '/usr/bin/hab', '/usr/local/bin/hab']

      candidates.each do |path|
        return path if ::File.executable?(path)
      end
      nil
    end

    # Environment hash that accepts the Habitat license non-interactively.
    # Prevents hab CLI commands from blocking on an interactive prompt.
    def hab_env
      env = { 'HAB_LICENSE' => 'accept-no-persist' }
      env['FS_ROOT'] = windows_fs_root if windows?
      env
    end

    # Reads a Machine-scoped environment variable straight from the registry, or nil
    # when it is not set or the registry is unavailable. LoadError is a ScriptError,
    # not a StandardError, so it is named explicitly: a missing win32/registry must
    # not abort the converge. Callers decide their own fallback (e.g. ENV).
    def windows_machine_env(name)
      require 'win32/registry'
      ::Win32::Registry::HKEY_LOCAL_MACHINE.open(
        'SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
      ) { |reg| reg[name] }
    rescue LoadError, StandardError
      nil
    end

    def windows_machine_fs_root
      windows_machine_env('FS_ROOT')
    end

    # Habitat uses FS_ROOT, then SystemDrive; hab.exe's location is not its store.
    def windows_fs_root
      configured = respond_to?(:new_resource) ? new_resource.windows_target_dir : nil
      existing = [windows_machine_fs_root, ENV['FS_ROOT']].find { |value| !value.to_s.strip.empty? }
      normalize = ->(value) { "#{value.tr('/', '\\').sub(/\\+\z/, '')}\\" }
      system_root = normalize.call(ENV['SystemDrive'] || ENV['SYSTEMDRIVE'] || 'C:')
      if configured && !existing && ::File.directory?("#{system_root.tr('\\', '/')}hab/pkgs")
        existing = system_root
      end
      if configured && existing && !normalize.call(configured).casecmp?(normalize.call(existing))
        raise Chef::Exceptions::ValidationFailed,
              'windows_target_dir must agree with the existing FS_ROOT or Habitat store; relocating Habitat is not supported.'
      end

      root = configured || existing || ENV['SystemDrive'] || ENV['SYSTEMDRIVE'] || 'C:'
      unless root.match?(%r{\A[A-Za-z]:(?:[\\/][\w .-]+)*[\\/]?\z}) &&
             root.tr('\\', '/').split('/').none? { |part| %w(. ..).include?(part) }
        raise Chef::Exceptions::ValidationFailed, 'Habitat FS_ROOT must be an absolute Windows filesystem path.'
      end
      normalize.call(root)
    end

    def windows_msi_target_option
      root = windows_fs_root
      root = "\"#{root}\\\"" if root.include?(' ')
      "TARGETDIR=#{root}"
    end

    # Returns the platform-correct base path for a Habitat package.
    # pkg is in 'origin/name' form, e.g. 'chef/chef-infra-client'.
    def hab_pkg_root(pkg)
      if windows?
        "#{windows_fs_root.tr('\\', '/')}hab/pkgs/#{pkg}"
      elsif platform?('mac_os_x')
        "/opt/hab/pkgs/#{pkg}"
      else
        "/hab/pkgs/#{pkg}"
      end
    end

    # Returns Habitat's platform-default binlink directory for chef-client. Shared by
    # chef_client_updater_enterprise_binlinks and chef_client_updater_enterprise_install,
    # whose scheduler resource reconvergence relies on the binlink being at this path.
    def chef_client_binlink_dir
      if windows?
        "#{windows_fs_root}hab\\bin"
      elsif platform?('mac_os_x')
        '/usr/local/bin'
      else
        '/bin'
      end
    end

    # Returns the full stable path to the chef-client binlink: a real symlink on
    # Linux/macOS, a generated `.bat` shim on Windows. This is a convenience path
    # exposed for other resources.
    def chef_client_binlink_path
      if windows?
        "#{chef_client_binlink_dir}\\chef-client.bat"
      else
        "#{chef_client_binlink_dir}/chef-client"
      end
    end

    # Returns the path a scheduler resource's `chef_binary_path` should point at.
    #
    # On Linux/macOS this is the fully-versioned path *inside* the Habitat package,
    # because the binlink there is a bare symlink at a well-known, mutable location
    # (/bin/chef-client).
    #
    # Windows is deliberately the exception. `hab pkg binlink` does not create a
    # symlink there; it generates a .bat shim whose *contents* name the resolved,
    # fully-versioned package path, so the version is pinned inside the file rather
    # than by the path used to reach it. Chef core's own
    # Chef::Resource::Helpers::PathHelpers#chef_client_hab_binary_path — the default
    # for every chef_client_* scheduler resource's chef_binary_path — short-circuits
    # to exactly this shim on Windows.
    def chef_client_hab_binary_path(pkg, version = nil)
      target_dir = hab_pkg_dir_for(pkg, version)
      return unless target_dir

      if windows?
        binlink = chef_client_binlink_path
        return binlink if windows_binlink_targets?(binlink, target_dir)

        Chef::Log.warn(
          "chef_client_updater_enterprise: #{binlink} does not reference #{target_dir}, so it would " \
          'schedule the wrong chef-client version; pointing the schedule at the versioned Habitat ' \
          'path instead. Set manage_binlinks true (or refresh the binlink) to keep the two aligned.'
        )
      end

      bin_name = windows? ? 'chef-client.bat' : 'chef-client'
      ::File.join(target_dir, 'bin', bin_name)
    end

    # True when the Windows `.bat` binlink shim at `path` names the Habitat package
    # directory `target_dir` — i.e. the shim really does resolve to that exact
    # version/release. Compares on the trailing ORIGIN/NAME/VERSION/RELEASE ident
    # rather than the whole string so the drive/root prefix and separator style the
    # shim happens to use are irrelevant (hab_pkg_dirs yields forward slashes on
    # Windows; `hab pkg binlink` writes backslashes). The ident must stand alone, so
    # 19.3.15 does not match 19.3.150 and `chef` does not match `xchef`. Shared by
    # chef_client_hab_binary_path and the binlinks resource's idempotency guard.
    def windows_binlink_targets?(path, target_dir)
      return false unless target_dir
      return false unless ::File.exist?(path)

      ident = target_dir.tr('\\', '/').split('/').last(4).join('\\')
      ::File.read(path).tr('/', '\\').match?(/(?<![\w.-])#{Regexp.escape(ident)}(?![\w.-])/)
    rescue Errno::ENOENT
      false
    end

    # Returns the VERSION/RELEASE subdirectory paths under hab_pkg_root(pkg), oldest
    # first. This is the ONE place release order is decided: every consumer (install's
    # early return, hab_pkg_dir_for, binlinks, the scheduler path, cleanup retention)
    # reads `.last` or filters this list, so none may sort on its own.
    #
    # Order is VERSION first, then RELEASE, matching `hab pkg list` (habitat_core's
    # PackageIdent::by_parts_cmp); see hab_release_sort_key. Release timestamps alone
    # are not enough: a rebuild of 19.4.46 made after 19.4.46.1 has the newer
    # timestamp but is still the older version.
    # Returns an empty array if the root directory does not exist.
    #
    # Only release directories containing an IDENT file count. A release
    # directory without IDENT is a partial or failed unpack: it is not treated
    # as installed (so install retries / fails loudly), and because cleanup
    # enumerates through here it is never deleted by this cookbook either.
    # A symlinked IDENT does not count (same rule as migrate-ice's os.Lstat).
    def hab_pkg_dirs(pkg)
      root = hab_pkg_root(pkg)
      return [] unless ::File.directory?(root)

      ::Dir.glob("#{root}/*/*")
           .select { |d| ::File.directory?(d) && regular_ident?(::File.join(d, 'IDENT')) }
           .sort_by { |d| hab_release_sort_key(d) }
    end

    # Sort key for a .../VERSION/RELEASE directory: [valid, numbers, plain, extension,
    # release, version text]. Mirrors habitat_core's version_sort and by_parts_cmp:
    #
    # * the version is the first run of digits and dots (the regex is unanchored, as in
    #   Habitat's split_version) followed by an optional extension; each dot-separated
    #   number compares numerically (19.4.9 < 19.4.10), and missing trailing numbers
    #   count as 0 (19.4.46 == 19.4.46.0 < 19.4.46.1);
    # * on equal numbers a version WITHOUT an extension beats one with it
    #   (1.0.0 > 1.0.0-alpha1), and two extensions compare as text; a single leading
    #   '-' is dropped from the extension;
    # * equal versions fall back to the release, compared as text.
    #
    # Habitat treats an unparseable version as "less than" whatever it is compared with,
    # which is not a total order. Here such a directory gets a leading 0 and so sorts
    # below every parseable one (never raising and never outranking a real release),
    # ordered among itself by release. The version text ends the key only so equal
    # keys stay deterministic. Every key has the same shape and types, so sort_by never
    # compares across types. Plain Ruby, no Gem::Version: that class
    # rejects extensions Habitat accepts and ranks them differently.
    def hab_release_sort_key(dir)
      version = hab_dir_version(dir).to_s
      release = ::File.basename(dir)
      match = version.match(/([\d.]+)(.+)?/)
      parts = match && match[1].split('.', -1)
      return [0, [], 0, '', release, version] unless parts&.all? { |part| part.match?(/\A\d+\z/) }

      numbers = parts.map(&:to_i)
      numbers.pop while numbers.last&.zero?
      extension = match[2]
      extension = extension[1..] if extension && extension.length > 1 && extension.start_with?('-')
      [1, numbers, extension ? 0 : 1, extension.to_s, release, version]
    end

    # The newest complete release directory of `pkg` for `version`, or nil, where
    # "newest" is hab_pkg_dirs order (version, then release). A nil or 'latest'
    # version means the newest release of any version; an explicit version means the
    # newest release of exactly that version, so a rollback pin is never silently
    # resolved to a newer release.
    def hab_pkg_dir_for(pkg, version = nil)
      dirs = hab_pkg_dirs(pkg)
      return dirs.last if version.nil? || version == 'latest'

      dirs.select { |d| hab_dir_version(d) == version }.last
    end

    # Extracts the VERSION component (second-to-last path segment) from a
    # hab_pkg_dirs-style directory path (.../ORIGIN/NAME/VERSION/RELEASE).
    def hab_dir_version(dir)
      dir.split('/')[-2]
    end

    # True only for a regular IDENT file; a symlink, directory or missing
    # path does not count.
    def regular_ident?(path)
      !::File.symlink?(path) && ::File.file?(path)
    end

    # Idents of the OTHER installed Habitat packages (any origin/name) that depend
    # on `ident` (origin/name/version/release), found by scanning the DEPS and
    # TDEPS files Habitat writes into every package directory. Habitat refuses to
    # uninstall a package another installed package depends on ("It is a
    # dependency of N packages"), so callers use this to skip such releases up
    # front instead of failing the converge. Pure filesystem reads, so the check
    # is identical on Linux, macOS and Windows and needs no hab CLI. Like
    # hab_pkg_dirs, a directory only counts as an installed package when it holds
    # a regular IDENT file.
    def hab_pkg_dependents(pkg, ident)
      pkgs_root = hab_pkg_root(pkg).delete_suffix("/#{pkg}")
      ::Dir.glob("#{pkgs_root}/*/*/*/*").sort.filter_map do |dir|
        next unless ::File.directory?(dir) && regular_ident?(::File.join(dir, 'IDENT'))

        owner = dir.delete_prefix("#{pkgs_root}/")
        next if owner == ident

        owner if %w(DEPS TDEPS).any? { |name| hab_deps_file_lists?(::File.join(dir, name), ident) }
      end
    end

    # True when the DEPS/TDEPS file at `path` lists `ident`, one ident per line.
    # A missing file simply means "no dependencies recorded".
    def hab_deps_file_lists?(path, ident)
      return false unless ::File.file?(path)

      ::File.readlines(path).any? { |line| line.strip == ident }
    rescue Errno::ENOENT
      false
    end

    # Builds the full 'origin/name/version/release' ident string for a directory
    # returned by hab_pkg_dirs(pkg), or nil if it doesn't have the expected
    # VERSION/RELEASE shape. Shared by chef_client_updater_enterprise_binlinks
    # (resolving the just-installed package to binlink) and
    # chef_client_updater_enterprise_cleanup (enumerating installed idents), so
    # both build the ident the same way.
    def hab_ident_for_dir(pkg, dir)
      root = hab_pkg_root(pkg)
      rel = dir.delete_prefix("#{root}/")
      parts = rel.split('/')
      return unless parts.length >= 2

      "#{pkg}/#{parts.first}/#{parts[1]}"
    end

    # Maps Ohai's platform/platform_version to the values sent as the Commercial
    # Download API's `p` and `pv` parameters.
    #
    # The API does NOT accept arbitrary platform names. omnitruck-service derives the
    # package format from `p` via a fixed lookup table
    # (`clients/omnitruck/package_manager_mapping.go`), and a name missing from that
    # table is rejected outright:
    #
    #   HTTP 400 {"message":"Unable to derive package manager for platform 'almalinux'"}
    #
    # Verified live against chefdownload-commercial.chef.io. Rejected: `almalinux`,
    # `oracle`, `oracleserver`, `scientific`, `xenserver`, `opensuse`. Accepted as-is:
    # `el`, `redhat`, `centos`, `rocky`, `fedora`, `amazon`, `suse`, `sles`,
    # `opensuseleap`, `debian`, `ubuntu`, `linuxmint`, `windows`. So the ONLY work
    # needed here is aliasing the handful of names the API rejects — everything else
    # passes through unchanged. `almalinux` and `oracle` are not hypothetical: they
    # are Kitchen-tested platforms, and without this the install fails with a 400.
    #
    # Passing `pm` explicitly does not avoid this. That skips the derivation step but
    # leaves the unrecognized name in the database lookup, which then fails with
    # `{"message":"Product information not found."}` instead. Verified live.
    #
    # `pv` is sent because the API documents it, but the metadata endpoint DISCARDS
    # it: `DynamoServices#ProductMetadata` sets `params.PlatformVersion = ""` before
    # the lookup, and does not include it in its validation flags. Verified live —
    # `pv` omitted, `9`, `9.4`, `7`, `99` and `garbage` all return the identical
    # artifact for `p=el`. Do not reintroduce version-derivation logic here (major
    # version truncation, `amazon 2` -> `el 7`, etc.); it cannot affect the response.
    # chef-ice publishes exactly one artifact per platform-family/architecture, so
    # there is no platform-version compatibility fallback to reimplement either.
    def download_api_platform_info
      platform = node['platform']
      [DOWNLOAD_API_PLATFORM_ALIASES.fetch(platform, platform), node['platform_version']]
    end

    # Ohai normalizes x64 on Windows but older releases pass the WMI SystemType
    # through unchanged on Windows ARM. The Download API uses aarch64 for ARM64.
    def download_api_architecture
      machine = node['kernel']['machine']
      case machine.to_s.downcase
      when 'aarch64', 'arm64', 'arm64-based pc'
        'aarch64'
      when 'x86_64', 'amd64', 'x64-based pc'
        'x86_64'
      else
        machine
      end
    end

    # Queries Chef's Commercial Download API `metadata` endpoint and returns a
    # { 'url' =>, 'sha256' =>, 'version' => } Hash for the requested artifact.
    #
    # This replaces the mixlib-install gem, which was only used for these three
    # values (see AGENTS.md "Dependencies").
    #
    # `direct: true` makes the API return the `/files/...` URL, whose path ends in
    # the real .rpm/.deb/.msi filename, instead of the `/download` handler URL.
    # install derives the package type from that path (package_extension_from_url)
    # and fails on a URL it cannot derive one from, so this is required.
    #
    # `platform_version` is sent as the API's `pv`, which the API discards (see
    # #download_api_platform_info).
    def commercial_artifact_metadata(product:, version:, channel:, license_key:,
                                     platform:, platform_version:, architecture:)
      query = {
        'p' => platform,
        'pv' => platform_version,
        'm' => architecture,
        'v' => version,
        'license_id' => license_key,
        'direct' => 'true',
      }

      path = "/#{channel}/#{product}/metadata?#{URI.encode_www_form(query)}"
      body = commercial_api_get(path, license_key)

      begin
        data = JSON.parse(body)
      rescue JSON::ParserError => e
        raise 'Chef Commercial Download API returned an unparseable response for ' \
              "#{product} #{version}: #{scrub_license_key(e.message, license_key)}"
      end

      raise "Chef Commercial Download API returned a non-object response for #{product} #{version}" unless data.is_a?(Hash)

      missing = %w(url sha256 version).select { |k| data[k].to_s.empty? }
      unless missing.empty?
        raise "Chef Commercial Download API response for #{product} #{version} is missing " \
              "#{missing.join(', ')}: #{scrub_license_key(body.to_s, license_key)}"
      end

      data
    end

    # Performs a GET against the Commercial Download API, retrying transient
    # network failures. Uses Chef::HTTP::Simple so the request honors the same
    # proxy configuration (Chef::Config[:http_proxy] et al) as remote_file.
    #
    # The license key is embedded in the query string, so EVERY error path scrubs
    # it before the message can reach a log or an exception backtrace.
    def commercial_api_get(path, license_key, retries: 3, retry_delay: 3)
      require 'chef/http/simple'
      require 'net/http'

      attempt = 0
      begin
        attempt += 1
        Chef::HTTP::Simple.new(COMMERCIAL_DOWNLOAD_HOST).get(path)
      rescue *COMMERCIAL_RETRYABLE_ERRORS => e
        if attempt < retries
          sleep(retry_delay)
          retry
        end
        raise "Chef Commercial Download API request failed after #{attempt} attempts: " \
              "#{scrub_license_key(e.message, license_key)}"
      rescue OpenSSL::SSL::SSLError => e
        raise OpenSSL::SSL::SSLError,
              'Chef Commercial Download API SSL validation failed: ' \
              "#{scrub_license_key(e.message, license_key)}"
      rescue Net::HTTPClientException, Net::HTTPFatalError => e
        response = e.respond_to?(:response) ? e.response : nil
        code = response ? response.code.to_s : ''
        body = response ? response.body.to_s : ''

        # 5xx is worth another attempt; 4xx (bad license, unknown version) never is.
        if code.start_with?('5') && attempt < retries
          sleep(retry_delay)
          retry
        end

        hint = case code
               when '403' then ' (check that license_key is valid and entitled to this product)'
               when '400', '404' then ' (check product_name, version, channel, platform and architecture)'
               else ''
               end
        raise "Chef Commercial Download API returned HTTP #{code}#{hint}: " \
              "#{scrub_license_key(body.empty? ? e.message : body, license_key)}"
      end
    end

    # Removes a license key from a string so it never lands in a log or exception.
    def scrub_license_key(text, license_key)
      return text.to_s if license_key.nil? || license_key.to_s.empty?

      text.to_s
          .gsub(license_key.to_s, 'REDACTED')
          .gsub(URI.encode_www_form_component(license_key.to_s), 'REDACTED')
    end

    # Extracts the package file extension (without the leading dot) from a download
    # URL, or nil when the URL's path does not end in a known package extension.
    def package_extension_from_url(url)
      path = URI.parse(url.to_s).path.to_s
      ext = ::File.extname(path).delete_prefix('.').downcase
      PACKAGE_EXTENSIONS.include?(ext) ? ext : nil
    rescue URI::InvalidURIError
      nil
    end

    # True when the native package manager records exactly `version` of
    # pkg_name (rpm's VERSION field; release is not compared).
    def native_version_installed?(pkg_name, version)
      !version.nil? && current_native_version(pkg_name) == version
    end

    # File name Windows Installer recorded for the installed MSI of exactly
    # `version` (SourceList PackageName), or nil when there is not exactly one
    # match. A maintenance install is accepted only from a package with that
    # name; any other name fails SecureRepair with 1603.
    def windows_msi_package_name(pkg_name, version)
      return unless windows? && version

      # Single-quoted PowerShell literals: double any embedded quote.
      ps_name = pkg_name.to_s.gsub("'", "''")
      ps_ver = version.to_s.gsub("'", "''")
      script = <<~PS1
        $paths = 'HKLM:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\*',
                 'HKLM:\\SOFTWARE\\WOW6432Node\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\*'
        $codes = @(Get-ItemProperty -Path $paths -ErrorAction SilentlyContinue |
          Where-Object { $_.DisplayName -like ('*' + [WildcardPattern]::Escape('#{ps_name}') + '*') -and $_.DisplayVersion -eq '#{ps_ver}' -and $_.PSChildName -match '^{[0-9A-Fa-f-]{36}}$' } |
          ForEach-Object { $_.PSChildName } | Sort-Object -Unique)
        if ($codes.Count -ne 1) { exit 1 }
        (New-Object -ComObject WindowsInstaller.Installer).ProductInfo($codes[0], 'PackageName')
      PS1
      cmd = Mixlib::ShellOut.new(['powershell.exe', '-NoProfile', '-Command', script], timeout: 30)
      cmd.run_command
      return unless cmd.exitstatus.zero?

      name = cmd.stdout.strip
      name.match?(%r{\A[^\\/:*?"<>|]+\.msi\z}i) ? name : nil
    end

    # Returns the currently installed native package version, or nil if not installed.
    # Uses dpkg/rpm on Linux and the Programs and Features registry on Windows. macOS
    # has no caller (its guard is the Habitat package directory), so it is not queried.
    def current_native_version(pkg_name)
      if platform_family?('debian')
        cmd = Mixlib::ShellOut.new("dpkg-query -W -f='${Version}' #{pkg_name}", timeout: 15)
        cmd.run_command
        return unless cmd.exitstatus.zero?

        ver = cmd.stdout.strip
        ver.empty? ? nil : ver
      elsif platform_family?('rhel', 'fedora', 'amazon', 'suse')
        cmd = Mixlib::ShellOut.new("rpm -q --queryformat '%{VERSION}' #{pkg_name}", timeout: 15)
        cmd.run_command
        return unless cmd.exitstatus.zero?

        ver = cmd.stdout.strip
        (ver.empty? || ver.include?('not installed')) ? nil : ver
      elsif windows?
        # chef-ice's MSI registers DisplayName as "Chef Infra (air-gapped) - chef-ice",
        # not the bare product name — match on substring rather than exact equality.
        script = <<~PS1
          $paths = 'HKLM:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\*',
                   'HKLM:\\SOFTWARE\\WOW6432Node\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\*'
          Get-ItemProperty -Path $paths -ErrorAction SilentlyContinue |
            Where-Object { $_.DisplayName -like '*#{pkg_name}*' } |
            Select-Object -First 1 -ExpandProperty DisplayVersion
        PS1
        cmd = Mixlib::ShellOut.new(
          ['powershell.exe', '-NoProfile', '-Command', script],
          timeout: 15
        )
        cmd.run_command
        return unless cmd.exitstatus.zero?

        ver = cmd.stdout.strip
        ver.empty? ? nil : ver
      end
    end

    # Derives the root of the currently running Chef installation.
    # Uses the loaded chef gem path which is reliable under both omnibus and Habitat.
    # Omnibus: /opt/chef/embedded/lib/ruby/gems/X.Y.Z/gems/chef-VERSION → root /opt/chef
    # Habitat: /hab/pkgs/chef/chef-infra-client/VERSION/RELEASE/lib/ruby/gems/X.Y.Z/gems/chef-VERSION → root /hab/pkgs/chef/chef-infra-client/VERSION/RELEASE
    def running_chef_root
      gem_path = Gem.loaded_specs['chef'].full_gem_path
      normalized = gem_path.gsub('\\', '/')

      if normalized.include?('/hab/pkgs/')
        # Extract up to /hab/pkgs/origin/name/version/release
        before, after = normalized.split('/hab/pkgs/', 2)
        parts = after.split('/')
        "#{before}/hab/pkgs/#{parts[0..3].join('/')}"
      elsif normalized.include?('/embedded/')
        # Omnibus: /opt/chef/embedded/lib/... → /opt/chef
        normalized.split('/embedded/').first
      elsif normalized.downcase.include?('/opscode/chef')
        # Windows omnibus: C:/opscode/chef/embedded/... → C:/opscode/chef
        normalized.split('/embedded/').first
      else
        # Fallback
        ::File.expand_path('../..', RbConfig::CONFIG['bindir'])
      end
    end

    # Repairs the current process's PATH on Windows so that plain executable
    # names shipped with the OS (notably `msiexec`) resolve.
    #
    # Two independent breakages are handled, both seen on accounts that have
    # never interactively logged on (CI's `net user /add` test user driven
    # over WinRM is the canonical case):
    #
    #   1. Literal, unexpanded `%SystemRoot%`-style tokens inherited from the
    #      default user profile template. Mixlib::ShellOut does a literal
    #      directory search with no `%` expansion, so those entries resolve to
    #      nothing.
    #   2. A PATH that omits the Windows system directories entirely, which
    #      expansion alone obviously cannot fix.
    #
    # Both surface identically as "'msiexec' is not recognized as an internal
    # or external command" even though msiexec.exe is present on disk. No-op
    # on non-Windows.
    def repair_windows_path!
      return unless windows?

      path = ENV['PATH'].to_s
      path = path.gsub(/%([^%]+)%/) { ENV[Regexp.last_match(1)] || Regexp.last_match(0) } if path.include?('%')

      # Hardcoded rather than ::File::PATH_SEPARATOR: this branch only ever runs
      # on Windows, where the separator is always ';' regardless of what the Ruby
      # interpreter running the spec suite reports.
      sep = ';'
      system_root = ENV['SystemRoot'] || ENV['windir'] || 'C:\\Windows'
      system32 = ::File.join(system_root, 'System32').tr('/', '\\')
      required = [
        system32,
        system_root.tr('/', '\\'),
        ::File.join(system32, 'Wbem').tr('/', '\\'),
        ::File.join(system32, 'WindowsPowerShell', 'v1.0').tr('/', '\\'),
      ]

      existing = path.split(sep).map { |d| d.tr('/', '\\').chomp('\\').downcase }
      missing = required.reject { |d| existing.include?(d.chomp('\\').downcase) }

      ENV['PATH'] = ([path] + missing).reject(&:empty?).join(sep)
    end

    # Returns true if `path` is itself a filesystem mount point (e.g. a dedicated
    # block device mounted at /opt/chef, which some users use to keep the
    # omnibus install isolated from the root drive image). Compares the device
    # ID of `path` against its parent directory's device ID - they differ only
    # when `path` is where a separate filesystem is mounted. Deleting such a
    # directory outright always raises Errno::EBUSY ("Device or resource
    # busy"), even when empty, so callers must empty its contents instead of
    # removing the directory itself. Not meaningful on Windows.
    def mount_point?(path)
      return false unless ::File.directory?(path)

      ::File.stat(path).dev != ::File.stat(::File.dirname(path)).dev
    end

    # Returns true if the currently executing Chef process is running from a legacy omnibus install.
    def running_under_omnibus?
      root = running_chef_root
      if windows?
        root.casecmp?('c:/opscode/chef') || root.casecmp?('c:\\opscode\\chef') ||
          root.downcase.start_with?('c:/opscode/chef/', 'c:\\opscode\\chef\\')
      else
        root.start_with?('/opt/chef')
      end
    end

    # Returns true if the currently executing Chef process is running from a Habitat package.
    def running_under_hab?
      running_chef_root.tr('\\', '/').include?('/hab/pkgs/')
    end

    # Returns the full Habitat ident (origin/name/version/release) of the currently running
    # Chef process, or nil if not running under Habitat.
    def running_hab_ident
      return unless running_under_hab?

      parts = running_chef_root.tr('\\', '/').split('/hab/pkgs/').last.split('/')
      return unless parts.length >= 4

      parts[0..3].join('/')
    end
  end
end
