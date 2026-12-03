# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "./base_email"
require "./notification_email"

module Facet
  # The batched email of the `digest` delivery mode.
  #
  # Sent by `Notification::DigestEmailJob` (fanned out by the hourly
  # `Cron::NotificationEmailDigest` sweep) with up to `digest_max_items`
  # unread notifications, newest first. When more rows qualify, the email
  # ends with an "and K more" line linking to the app home — the bell is a
  # panel, not a route, so there is no per-account inbox page to link.
  #
  # Action descriptors are never rendered (they are one-shot, RBAC-checked
  # POSTs — a GET from a mail client is a CSRF/prefetch hazard). Every
  # interpolated field is escaped in the html template.
  #
  # ## Language
  #
  # One concrete subclass per supported language (`En`, `Fr`), selected by
  # `build` from the recipient's `core.language`; an unknown code falls back
  # to English. The subclasses are concrete for the same Habitat-settings
  # reason `NotificationInstantEmail` documents.
  module NotificationDigestEmail
    # Builds the language-appropriate email.
    def self.build(
      email_address : String,
      language : String?,
      items : Array(NotificationEmailItem),
      total : Int32,
      home_url : String,
      settings_url : String,
    ) : NotificationDigestEmailEn | NotificationDigestEmailFr
      case NotificationEmail.normalize_language(language)
      when "fr"
        NotificationDigestEmailFr.new(email_address, items, total, home_url, settings_url)
      else
        NotificationDigestEmailEn.new(email_address, items, total, home_url, settings_url)
      end
    end
  end

  # The English digest email.
  class NotificationDigestEmailEn < BaseEmail
    def initialize(
      @email_address : String,
      @items : Array(NotificationEmailItem),
      @total : Int32,
      @home_url : String,
      @settings_url : String,
    )
    end

    to @email_address
    subject(@total == 1 ? @items.first.title : "#{@total} new notifications on Facet")
    header "List-Unsubscribe", "<#{@settings_url}>"

    # The number of items over the cap — the "and K more" count.
    def more_count : Int32
      Math.max(0, @total - @items.size)
    end

    templates text, html
  end

  # The French digest email.
  class NotificationDigestEmailFr < BaseEmail
    def initialize(
      @email_address : String,
      @items : Array(NotificationEmailItem),
      @total : Int32,
      @home_url : String,
      @settings_url : String,
    )
    end

    to @email_address
    subject(@total == 1 ? @items.first.title : "#{@total} nouvelles notifications sur Facet")
    header "List-Unsubscribe", "<#{@settings_url}>"

    def more_count : Int32
      Math.max(0, @total - @items.size)
    end

    templates text, html
  end
end
