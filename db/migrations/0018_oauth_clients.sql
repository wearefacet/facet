-- SPDX-License-Identifier: BUSL-1.1
-- Copyright (c) 2026 Amplitude Solutions Ltd

-- Dynamically registered OAuth/MCP public clients (RFC 7591).
--
-- Registration persists the client identity and its redirect_uris so the
-- MCP authorize branch can bind a client_id to the redirect targets its
-- owner registered. The table carries public client metadata only: Facet
-- serves public clients (token_endpoint_auth_method=none), so no secret
-- material lives here.

-- UP

CREATE TABLE oauth_clients (
    client_id     text PRIMARY KEY,
    redirect_uris jsonb NOT NULL,
    client_name   text DEFAULT NULL,
    issued_at     timestamp NOT NULL DEFAULT now()
);

-- DOWN

DROP TABLE IF EXISTS oauth_clients;
