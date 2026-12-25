# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

# ── Cache-staleness helper ──────────────────────────────────────────────────
#
# `cache.staleness_ttl_s` is `0` (disabled) in `config.test.yml`: examples
# truncate the projections table and seed some registries in memory, so a
# live bound would rebuild from truncated data mid-suite. Specs that exercise
# the bound swap the config singleton for the duration of the block, the same
# way `with_coalesce_window` (spec/document/coalesce_spec.cr) swaps in
# a coalescing window.

# Runs the block with `cache.staleness_ttl_s` set to *seconds*. Restores the
# previous config afterwards.
#
# Re-stamps the currency registry on entry: `Document::Create` and
# `Document::Update` call `Currency::Registry.ensure_fresh` on every write,
# and a TTL window older than the last seed registration would let that call
# rebuild the registry from the example's truncated projections — emptying
# it for every later money spec. Restores the seed registration on exit for
# the same reason: a block that outlives its bound and writes a document
# rebuilds the registry from the truncated table, and the restored config
# (`staleness_ttl_s: 0`) would never rebuild it back.
def with_cache_ttl(seconds : Int32, &) : Nil
  original = Facet::Config.instance
  Facet::Config.instance = original.with(
    cache: Facet::Config::CacheConfig.new(staleness_ttl_s: seconds),
  )
  Facet::Currency::Registry.mark_fresh
  yield
ensure
  Facet::Config.instance = original if original
  register_seed_currencies
end

# Mutable monotonic clock for `Util::CacheFreshness` consumers. Specs that
# exercise a TTL bound advance it instead of sleeping the bound out.
class SpecCacheClock
  property now : Time::Instant

  def initialize(@now : Time::Instant = Time.instant)
  end

  def advance(span : Time::Span) : Nil
    @now += span
  end
end

# Runs the block with `Util::CacheFreshness` reading *clock*. Restores the
# real clock afterwards.
def with_cache_clock(clock : SpecCacheClock, &) : Nil
  Facet::Util::CacheFreshness.with_clock(-> { clock.now }) do
    yield
  end
end
