# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "./base_email"
require "./notification_email"

module Facet
  # The one-notification email of the `instant` delivery mode.
  #
  # Sent by `Notification::InstantEmailJob` after the grace delay when the
  # recipient has not read the notification in-app. The body carries the
  # title, the full plain-text body, and a link to the source document. It
  # never renders the notification's `actions`: they are one-shot,
  # RBAC-checked POSTs, and a GET from a mail client is a CSRF/prefetch
  # hazard — the user acts from the app.
  #
  # Every interpolated field is escaped in the html template (`HTML.escape`);
  # titles and bodies are user- or Lua-authored.
  #
  # ## Language
  #
  # One concrete subclass per supported language (`En`, `Fr`) — Carbon's
  # `templates` macro resolves the ECR path from the concrete class name, so
  # the language choice is a class choice. `build` picks the subclass from
  # the recipient's `core.language`; an unknown code falls back to English.
  #
  # The subclasses are concrete on purpose: Carbon's `inherited` hook gives
  # an **abstract** subclass its own Habitat settings, which would detach it
  # from the adapter `BaseEmail.configure!` installs. A concrete subclass
  # inherits `BaseEmail`'s settings (see `lib/habitat` → `create`).
  module NotificationInstantEmail
    # Builds the language-appropriate email.
    def self.build(
      email_address : String,
      language : String?,
      title : String,
      body : String,
      url : String,
      settings_url : String,
    ) : NotificationInstantEmailEn | NotificationInstantEmailFr
      case NotificationEmail.normalize_language(language)
      when "fr"
        NotificationInstantEmailFr.new(email_address, title, body, url, settings_url)
      else
        NotificationInstantEmailEn.new(email_address, title, body, url, settings_url)
      end
    end
  end

  # The English instant email.
  class NotificationInstantEmailEn < BaseEmail
    def initialize(
      @email_address : String,
      @title : String,
      @body : String,
      @url : String,
      @settings_url : String,
    )
    end

    to @email_address
    subject @title
    header "List-Unsubscribe", "<#{@settings_url}>"
    templates text, html
  end

  # The French instant email.
  class NotificationInstantEmailFr < BaseEmail
    def initialize(
      @email_address : String,
      @title : String,
      @body : String,
      @url : String,
      @settings_url : String,
    )
    end

    to @email_address
    subject @title
    header "List-Unsubscribe", "<#{@settings_url}>"
    templates text, html
  end
end
