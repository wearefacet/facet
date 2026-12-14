# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "log"
require "./database"
require "./service"
require "./event/subscriber/doctype_cache"
require "./event/subscriber/app_cache"
require "./event/subscriber/role_cache"
require "./event/subscriber/system_settings_cache"
require "./event/subscriber/oidc_provider_cache"
require "./replication/manager"
require "./hooks/manager"
require "./webhook/manager"

module Facet
  # Boot helpers for the server entry point. They keep `main.cr`
  # declarative: the construction data (service-id prefixes) stays visible
  # at the boot site, while the repeated start choreography lives here once.
  #
  # Shutdown does NOT run through this module — `main.cr`'s `at_exit` block
  # keeps the explicit, ordered stop sequence. The termination-signal traps
  # that lead into it live in `Facet::Shutdown` (`./shutdown.cr`).
  module Boot
    # The five cache Pub/Sub subscribers booted before HTTP routes mount.
    alias CacheSubscriber = Event::Subscriber::DoctypeCache |
                            Event::Subscriber::AppCache |
                            Event::Subscriber::RoleCache |
                            Event::Subscriber::SystemSettingsCache |
                            Event::Subscriber::OidcProviderCache

    # Starts every cache Pub/Sub subscriber and returns them in start order
    # for the shutdown sequence. Subscribe-before-fetch ordering is
    # load-bearing (see each subscriber): with a Pub/Sub subscription live
    # before HTTP routes mount, any cache-owning mutation published after
    # startup is observed even before a request warms the cache. The ids
    # come from `Facet::Service` — one per-boot identity, shared with the
    # rest of the process.
    def self.start_cache_subscribers(redis_url : String) : Array(CacheSubscriber)
      subscribers = [
        Event::Subscriber::DoctypeCache.new(
          redis_url: redis_url,
          service_id: Facet::Service.service_id("facet-doctype-cache"),
        ),
        Event::Subscriber::AppCache.new(
          redis_url: redis_url,
          service_id: Facet::Service.service_id("facet-app-cache"),
        ),
        Event::Subscriber::RoleCache.new(
          redis_url: redis_url,
          service_id: Facet::Service.service_id("facet-role-cache"),
        ),
        Event::Subscriber::SystemSettingsCache.new(
          redis_url: redis_url,
          service_id: Facet::Service.service_id("facet-system-settings-cache"),
        ),
        Event::Subscriber::OidcProviderCache.new(
          redis_url: redis_url,
          service_id: Facet::Service.service_id("facet-oidc-provider-cache"),
        ),
      ]
      subscribers.each(&.start)
      subscribers
    end

    # Starts one subsystem manager after its process-wide singleton is
    # installed (the caller assigns `instance=` first, so Pub/Sub
    # invalidation works from the first event and the ordering stays
    # visible at the boot site). Builds the initial registry state from
    # the database and starts the manager.
    def self.start_manager(mgr : Subsystem::ManagerBase) : Nil
      Database.with_db(:read_write) { |db| mgr.start(db) }
    end

    # ── Boot dependency failures ──────────────────────────────────────
    #
    # PostgreSQL and Redis connect eagerly at boot: crystal-db preloads
    # the pool's initial connections, and the Redis client builds its
    # pool the same way. When one of them is down, the raw exception
    # names nothing — `DB::ConnectionRefused` carries an empty message
    # and the real reason ("Connection refused") sits deeper in the
    # cause chain — so the process died on an anonymous stack. These
    # helpers answer a named, actionable fatal on stderr and exit 1,
    # like the other boot fatals (`abort("DATABASE_URL is required")`).

    # The fatal for an unreachable PostgreSQL. Only a PostgreSQL connect
    # raises `DB::ConnectionRefused`, so the top-level rescue in `main.cr`
    # (which covers the server boot and every CLI command) can name the
    # service with certainty.
    def self.postgres_unreachable(ex : Exception) : NoReturn
      fatal(unreachable_message("PostgreSQL", database_targets, connection_reason(ex), database_hint))
    end

    # The fatal for an unreachable Redis. Called from the rescue around
    # the first `Event::Manager.new` in the server boot — its constructor
    # opens the Redis pool — and from the top-level rescue for
    # `Redis::Error`. A raw socket error is attributed only inside that
    # narrow rescue: at the top level it could also come from an outbound
    # call (a package registry, for example) and must not be misattributed.
    def self.redis_unreachable(ex : Exception) : NoReturn
      fatal(unreachable_message("Redis", redis_target, connection_reason(ex), redis_hint))
    end

    # The two-line fatal: what failed (service, target, reason) and the
    # remedy. Public for the boot spec.
    def self.unreachable_message(service : String, target : String, reason : String?, hint : String) : String
      first = "facet: cannot connect to #{service} at #{target}"
      first += " — #{reason}" if reason
      "#{first}\nfacet: #{hint}"
    end

    # The most specific message in an exception's cause chain:
    # `DB::ConnectionRefused` wraps the socket error with an empty message,
    # and the deepest message names the real failure ("Connection refused",
    # a DNS failure, an auth denial). `nil` when the chain says nothing.
    # Public for the boot spec.
    def self.connection_reason(ex : Exception) : String?
      deepest = ex.message.presence
      current = ex
      while current = current.cause
        deepest = current.message.presence || deepest
      end
      deepest
    end

    # A connection URL without its credentials, for the fatal line:
    # `host:port/path`. A password must never reach the terminal or a log.
    # Public for the boot spec.
    def self.connection_target(url : String, default_port : Int32) : String
      uri = URI.parse(url)
      path = uri.path.to_s
      path = "" if path == "/"
      "#{uri.host || "localhost"}:#{uri.port || default_port}#{path}"
    rescue URI::Error
      "(unparsable URL)"
    end

    # Prints the fatal and exits. `Process.exit` (not `exit`) skips the
    # at_exit teardown: on a failed boot nothing has started, and the
    # "graceful shutdown" banner would misreport a boot that never came
    # up. STDOUT is flushed first — piped output buffers, and the lines
    # the command printed so far must survive the fatal. A closed or
    # broken stdout must not stop the fatal from printing.
    private def self.fatal(message : String) : NoReturn
      STDOUT.flush rescue nil
      STDERR.puts message
      Process.exit(1)
    end

    # The database targets named in the fatal: the cluster entries (each
    # primary and, when distinct, its replica) when `database.cluster` is
    # set, else `DATABASE_URL` — the two sources `Database.init` opens
    # eagerly.
    private def self.database_targets : String
      cluster = Facet::Config.instance.database.cluster
      if cluster && !cluster.databases.empty?
        targets = [] of String
        cluster.databases.each do |db|
          targets << connection_target(db.url, 5432)
          if replica = db.replica
            unless replica.url == db.url
              targets << connection_target(replica.url, 5432)
            end
          end
        end
        targets.join(", ")
      elsif url = ENV["DATABASE_URL"]?
        connection_target(url, 5432)
      else
        "(no database URL configured)"
      end
    end

    private def self.database_hint : String
      if Facet::Config.instance.database.cluster
        "check that PostgreSQL is running and the database.cluster section of #{config_file} is correct"
      else
        "check that PostgreSQL is running and DATABASE_URL is correct"
      end
    end

    private def self.redis_target : String
      connection_target(Facet::Config.instance.event.url, 6379)
    end

    private def self.redis_hint : String
      "check that Redis is running and event.url in #{config_file} is correct"
    end

    # The config file the hints point at: the operator's explicit path, or
    # the per-environment default (the resolution `Config` applies).
    private def self.config_file : String
      ENV["FACET_CONFIG_FILE"]? || "config.#{Facet::Service.app_env}.yml"
    end
  end
end
