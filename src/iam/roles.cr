# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"

module Facet
  module IAM
    # Qualified projection id of the seeded `iam.Roles.anonymous` role
    # (`data/seeds/iam.Roles/documents.yml`).
    #
    # A roleless account that can authenticate runs under this role (B-120):
    # the login, refresh, and bootstrap session paths elect it when the
    # account holds no usable role. The frontend detects the state from
    # `/Api/iam/me` — `available_roles` empty and `active_role` this id.
    ANONYMOUS_ROLE_ID = "iam.Roles.anonymous"

    # Bare role name of the seeded anonymous role. A role document id is
    # derived from its immutable `name`, so the content carries the same
    # identity as `ANONYMOUS_ROLE_ID`.
    ANONYMOUS_ROLE_NAME = "anonymous"

    # True when the role content is the anonymous role, matched by its
    # immutable `name`.
    def self.anonymous_role_content?(content : JSON::Any?) : Bool
      content.try(&.as_h?).try(&.["name"]?).try(&.as_s?) == ANONYMOUS_ROLE_NAME
    end

    # True when a bundled document row targets the anonymous role. The
    # check uses both the qualified doctype/id and the content name so a
    # rewritten or renamed bundle row cannot slip past the gate.
    def self.anonymous_role_row?(qualified : String, doc_id : String?, content : JSON::Any?) : Bool
      qualified == "iam.Roles" &&
        (doc_id == ANONYMOUS_ROLE_ID || anonymous_role_content?(content))
    end
  end
end
