# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "log"
require "../doctype/definition_store"
require "../iam/role_store"
require "../iam/oidc/discovery"

module Facet
  module Cron
    # Removes expired entries from the process-wide definition, role, and
    # OIDC discovery caches. Capacity eviction does not depend on this task.
    class ProcessCacheExpirySweep
      Log = ::Log.for("facet.cron.process_cache_expiry_sweep")

      TASK_ID      = "cache.expiry_sweep"
      SCHEDULE_KEY = "cache.expiry_sweep_cron"
      DEFAULT_CRON = "* * * * *"

      record Report,
        definitions : Int32,
        roles : Int32,
        endpoints : Int32,
        keys : Int32

      def self.call : Nil
        report = sweep
        Log.debug do
          "Process cache expiry sweep: definitions=#{report.definitions} " \
          "roles=#{report.roles} endpoints=#{report.endpoints} keys=#{report.keys}"
        end
        nil
      end

      def self.sweep : Report
        discovery = Facet::IAM::OIDC::Discovery.sweep_expired
        Report.new(
          definitions: Facet::Doctype::DefinitionStore.sweep_expired,
          roles: Facet::IAM::RoleStore.sweep_expired,
          endpoints: discovery[:endpoints],
          keys: discovery[:keys],
        )
      end
    end
  end
end
