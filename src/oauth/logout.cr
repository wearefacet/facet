# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "uri"
require "./authorize"
require "./redirect_uri"

module Facet
  module OAuth
    # RP-Initiated Logout support for the browser OAuth flow.
    #
    # A browser app cannot clear Facet's own session cookie: it lives on the
    # Facet origin. It sends the browser back here with a registered return
    # address (`post_logout_redirect_uri`), the route ends the browser
    # session, clears the cookies, and sends the browser to the return
    # address. The return address must belong to the app registration — an
    # unregistered target is refused with a protocol error, never redirected.
    module Logout
      # The validated redirect target for a completed sign-out.
      record Target,
        redirect_uri : String,
        state : String?

      # Resolves and validates the post-logout redirect target.
      #
      # Returns nil when the caller named no return address (the route falls
      # back to the local login page). Raises `Authorize::InvalidRequest` on
      # a missing `client_id`, an unknown or inactive app, or a return
      # address outside the app's registered redirect URIs — the same rule
      # the authorize flow applies to `redirect_uri`.
      def self.resolve_target(
        db : DB::Connection,
        client_id : String?,
        post_logout_redirect_uri : String?,
        state : String?,
      ) : Target?
        uri = post_logout_redirect_uri.try(&.strip)
        return nil if uri.nil? || uri.empty?

        cid = client_id.try(&.strip)
        if cid.nil? || cid.empty?
          raise Authorize::InvalidRequest.new("invalid_request",
            "Missing 'client_id'", 400)
        end

        app = Authorize.find_active_app(db, cid)
        unless app
          raise Authorize::InvalidRequest.new("invalid_client",
            "No active application matches this client_id", 400)
        end

        unless RedirectUri.match?(app.redirect_uris, uri)
          raise Authorize::InvalidRequest.new("invalid_request",
            "post_logout_redirect_uri does not match any registered URI", 400)
        end

        Target.new(
          redirect_uri: append_state(uri, state),
          state: state,
        )
      end

      # Appends the opaque `state` parameter to the return address, keeping
      # any existing query intact (registered entries carry no query, so this
      # is defensive). The value is form-encoded.
      private def self.append_state(uri : String, state : String?) : String
        return uri if state.nil? || state.empty?
        separator = uri.includes?('?') ? "&" : "?"
        "#{uri}#{separator}state=#{URI.encode_www_form(state)}"
      end
    end
  end
end
