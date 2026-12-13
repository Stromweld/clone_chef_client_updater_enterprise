# frozen_string_literal: true
#
# Cookbook:: chef_client_updater_enterprise
# Resource:: cleanup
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

require 'shellwords'

unified_mode true

resource_name :chef_client_updater_enterprise_cleanup
provides :chef_client_updater_enterprise_cleanup

use 'partials'

property :keep_versions, Integer,
         callbacks: { 'must be at least 1' => ->(v) { v >= 1 } },
         default: 1,
         description: 'Number of newest Habitat releases to retain, ordered by version and then release (as `hab pkg list` does).'

default_action :cleanup

action_class do
  include ChefClientUpdaterEnterprise::Helpers
end

action :cleanup do
  idents = hab_pkg_dirs(new_resource.habitat_package).filter_map { |dir| hab_ident_for_dir(new_resource.habitat_package, dir) }

  if idents.length <= new_resource.keep_versions
    Chef::Log.debug(
      "chef_client_updater_enterprise_cleanup: #{idents.length} version(s) installed, " \
      "keeping #{new_resource.keep_versions}. Nothing to remove."
    )
    return
  end

  # Keep the last N (most recent), remove the rest (oldest first)
  to_remove = idents[0..-(new_resource.keep_versions + 1)]

  # Never remove the Habitat package backing the currently running Chef process
  current_ident = running_hab_ident
  if current_ident && to_remove.include?(current_ident)
    to_remove.delete(current_ident)
    Chef::Log.warn(
      "chef_client_updater_enterprise_cleanup: Excluding currently running ident #{current_ident} from removal."
    )
  end

  to_remove.each do |ident|
    _origin, _name, version, release = ident.split('/', 4)

    unless version && release
      Chef::Log.warn(
        "chef_client_updater_enterprise_cleanup: Skipping malformed Habitat ident #{ident.inspect}"
      )
      next
    end

    # Habitat refuses to uninstall a release another installed package depends on
    # (e.g. the Chef Workstation's own chef-infra-client). Skip it, loudly, rather
    # than failing the converge; any other uninstall failure still fails it.
    dependents = hab_pkg_dependents(new_resource.habitat_package, ident)
    unless dependents.empty?
      Chef::Log.warn(
        "chef_client_updater_enterprise_cleanup: Skipping #{ident}; installed Habitat package(s) " \
        "depend on it: #{dependents.join(', ')}."
      )
      next
    end

    execute "remove Habitat package #{ident}" do
      command "#{hab_binary.shellescape} pkg uninstall #{ident.shellescape}"
      environment hab_env
      only_if { ::File.directory?(::File.join(hab_pkg_root(new_resource.habitat_package), version, release)) }
    end
  end
end
