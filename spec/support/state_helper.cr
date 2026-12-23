# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

# ── Shared spec state reset ────────────────────────────────────────────────
#
# The per-example global hook resets caches and auth context before every
# example. Examples that run several scenarios in one `it` block truncate
# between scenarios and need the same fiber-local reset. Keep both paths on
# this single helper so a new cache cannot be forgotten in one place.

require "../../src/database"
require "../../src/doctype/definition_store"
require "../../src/grants/registry"
require "./db_helper"
require "./redis_helper"
require "./seeded_baseline_helper"

# Clears the module-level and fiber-local caches that mirror database rows.
def reset_spec_caches : Nil
  Facet::Doctype::DefinitionStore.cache.clear
  Facet::Grants::Registry.mark_stale
  Fiber.current.auth_context = nil
end

# Truncates the document tables and clears the matching caches.
# Pass `redis: true` only from examples tagged `redis`.
def reset_spec_state(*, redis : Bool = false) : Nil
  db_truncate_mutations
  reset_spec_caches
  redis_cleanup if redis
end

# Truncates every seeded-baseline table and clears the matching caches.
def reset_spec_tables : Nil
  with_db do |db|
    db.exec("TRUNCATE #{SeededBaseline::TABLES.join(", ")} RESTART IDENTITY CASCADE")
  end
  reset_spec_caches
end

# Truncates the notifications queue between inlined scenarios.
def reset_notification_scenario! : Nil
  reset_spec_state
  with_db(&.exec("TRUNCATE notifications"))
end
