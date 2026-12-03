# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "log"
require "json"
require "../database"
require "../config"
require "../iam/helpers"
require "../settings/service"
require "../settings/keys"
require "../doctype/definition_store"
require "../emails/notification_email"

module Facet
  module Notification
    # Shared helpers for the notification email channel.
    #
    # Both jobs and the `Send.send` hook read the recipient's effective mode,
    # check the §3.2 eligibility gate, and build the same links here, so the
    # rules live in one place. Notifications are low-quality data: every
    # helper is a best-effort read and callers swallow failures.
    module EmailChannel
      Log = ::Log.for("facet.notifications.email")

      # The recipient's effective `notifications.email` mode. A missing row
      # resolves to the registry default (`digest`). Returns the mode string.
      def self.mode(db : DB::Connection, account_id : String) : String
        if row = Settings::Service.get_value(db, account_id, "notifications", "email")
          row[0].as_s? || Settings::Keys::EMAIL_MODE_DIGEST
        else
          Settings::Keys::EMAIL_MODE_DIGEST
        end
      end

      # True when the instance-wide email switch is on.
      def self.enabled? : Bool
        Facet::Config.instance.notifications.enabled
      end

      # The recipient gate of §3.2: an active, non-service account with a
      # non-blank email, and the instance-wide switch on. Returns the
      # `AccountRow` when the account may receive mail, nil otherwise.
      def self.eligible_recipient(db : DB::Connection, account_id : String) : IAM::Helpers::AccountRow?
        return nil unless enabled?

        account = IAM::Helpers.find_account_by_id(db, account_id)
        return nil if account.nil?
        return nil unless account[:status] == "active"
        return nil if account[:service_account]
        return nil if account[:email].strip.empty?
        account
      end

      # The recipient's language (`en` / `fr`) from `core.language`, or nil
      # when unset (the email class falls back to English).
      def self.language(db : DB::Connection, account_id : String) : String?
        Settings::Service.get_value(db, account_id, "core", "language").try(&.[0].as_s?)
      end

      # The absolute URL of the source document a notification points at.
      def self.document_url(domain : String, doc_type : String, doc_id : String) : String
        "#{Facet::Config.instance.scheme_base_url}/#{domain}/#{doc_type}/#{doc_id}"
      end

      # The absolute URL of the app home — the "and K more" target. The bell
      # is a panel, not a route, so there is no inbox page to link.
      def self.home_url : String
        "#{Facet::Config.instance.scheme_base_url}/"
      end

      # The absolute URL of the notification settings chapter, for the email
      # footer and the `List-Unsubscribe` header.
      def self.settings_url : String
        "#{Facet::Config.instance.scheme_base_url}/Settings#notifications"
      end

      # The human label of a doctype (`DefinitionStore` label, falling back
      # to the raw name). Fetched through the definition cache; a missing
      # definition yields the raw doctype name.
      def self.doctype_label(db : DB::Connection, domain : String, doc_type : String) : String
        defn = Doctype::DefinitionStore.fetch(db, "#{domain}.#{doc_type}")
        defn.try(&.label) || doc_type
      end
    end
  end
end
