# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "../../src/cron/tasks"

describe Facet::Cron::Tasks do
  describe ".boot_entries" do
    it "lists the boot tasks in registration order" do
      Facet::Cron::Tasks.boot_entries.map(&.id).should eq([
        "sidecar.reconcile",
        "artifact.grant_prune",
        "tombstone.content_prune",
        "secrets.prune",
        "assistant.turn_sweep",
        "assistant.usage_prune",
        "mutations.compaction",
        "webhook.reconcile",
        "event.trim",
        "event.lag_check",
        "event.group_reconcile",
        "notifications.email_digest",
        "iam.redis_index_reconcile",
        "cache.expiry_sweep",
        "metrics.active_accounts_trim",
      ])
    end

    it "names the config key that owns each schedule" do
      Facet::Cron::Tasks.boot_entries.map(&.schedule_key).should eq([
        "sidecar.reconcile_cron",
        "artifact.grant_prune_cron",
        "tombstone.prune_cron",
        "secrets.prune_cron",
        "assistant.turn_sweep_cron",
        "assistant.usage_prune_cron",
        "mutations.compaction_cron",
        "webhook.reconcile_cron",
        "event.trim_cron",
        "event.lag_check_cron",
        "event.group_reconcile_cron",
        "notifications.email.digest_cron",
        "iam.redis_index_reconcile_cron",
        "cache.expiry_sweep_cron",
        "metrics.active_accounts_trim_cron",
      ])
    end

    it "carries the expressions from config, and every one parses" do
      entries = Facet::Cron::Tasks.boot_entries
      entries.map(&.cron).should eq([
        Facet::Config.instance.sidecar.reconcile_cron,
        Facet::Config.instance.artifact.grant_prune_cron,
        Facet::Config.instance.tombstone.prune_cron,
        Facet::Config.instance.secrets.prune_cron,
        Facet::Config.instance.assistant.turn_sweep_cron,
        Facet::Config.instance.assistant.usage_prune_cron,
        Facet::Config.instance.mutations.compaction_cron,
        Facet::Config.instance.webhook.reconcile_cron,
        Facet::Config.instance.event.trim_cron,
        Facet::Config.instance.event.lag_check_cron,
        Facet::Config.instance.event.group_reconcile_cron,
        Facet::Config.instance.notifications.digest_cron,
        Facet::Config.instance.iam_redis_index_reconcile_cron,
        Facet::Config.instance.cache.expiry_sweep_cron,
        Facet::Config.instance.metrics.active_accounts_trim_cron,
      ])

      entries.each do |entry|
        Facet::Cron::Parser.new(entry.cron).next(Time.utc).should be_a(Time)
      end
    end

    it "marks only the process-local cache sweep as unleased" do
      entries = Facet::Cron::Tasks.boot_entries

      entries.reject(&.leased).map(&.id).should eq(["cache.expiry_sweep"])
      entries.find { |entry| entry.id == "metrics.active_accounts_trim" }.try(&.leased).should be_true
    end
  end
end
