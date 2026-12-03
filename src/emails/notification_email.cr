# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "html"
require "./base_email"

module Facet
  # The view-model one notification renders into inside an email.
  #
  # The email classes take plain records, not `Notification::Item`: the
  # email layer must not depend on the store's read shape, and a record is
  # trivially testable. Every text field is user- or Lua-authored, so the
  # html template escapes it — see the templates' `HTML.escape` calls.
  record NotificationEmailItem,
    title : String,
    excerpt : String,
    doctype_label : String,
    url : String,
    created_at : Time

  # Shared rendering helpers for the two notification emails. Both take the
  # recipient's language (`en` / `fr`, from `core.language`) and pick the
  # matching template set; an unknown language falls back to English.
  module NotificationEmail
    # The language codes with a template set. Keep in sync with the
    # `templates/facet_notification_*_email_<lang>/` directories.
    LANGUAGES = Set{"en", "fr"}

    # Normalizes a language tag to a supported code. An unknown tag is
    # English — a mail in the wrong language is better than no mail.
    def self.normalize_language(language : String?) : String
      code = language.try(&.downcase.split('-').first?) || "en"
      LANGUAGES.includes?(code) ? code : "en"
    end

    # A plain-text excerpt of a notification body: line breaks and runs of
    # whitespace collapse to single spaces, and the text is cut to `limit`
    # characters with an ellipsis when longer.
    def self.excerpt(body : String, limit : Int32 = 200) : String
      flat = body.gsub(/\s+/, " ").strip
      return flat if flat.size <= limit
      "#{flat[0, limit].rstrip}…"
    end
  end
end
