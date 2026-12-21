# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../error"
require "../iam/helpers"
require "../rbac/write_enforcer"
require "../app/field_guard"
require "./row_access"
require "./relation_resolver"

module Facet
  module Document
    # One access order for writes to an existing document. Permission
    # arithmetic stays in RBAC::EnforcerSupport through WriteEnforcer.
    module Access
      record Result,
        doc_id : String

      def self.update(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
        auth_context : RBAC::AuthContext,
        authorize_path : Array(String)? = nil,
        expected_parents : Array(RowAccess::ParentRef)? = nil,
        skip_authorization : Bool = false,
      ) : Result | Facet::ServiceError
        existing(db, "update", domain, doc_type, doc_id, auth_context,
          authorize_path, expected_parents, skip_authorization)
      end

      def self.delete(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
        auth_context : RBAC::AuthContext,
        authorize_path : Array(String)? = nil,
        expected_parents : Array(RowAccess::ParentRef)? = nil,
        skip_authorization : Bool = false,
      ) : Result | Facet::ServiceError
        existing(db, "delete", domain, doc_type, doc_id, auth_context,
          authorize_path, expected_parents, skip_authorization)
      end

      def self.action(
        db : DB::Connection,
        domain : String,
        doc_type : String,
        doc_id : String,
        action_name : String,
        auth_context : RBAC::AuthContext,
        authorize_path : Array(String)? = nil,
        expected_parents : Array(RowAccess::ParentRef)? = nil,
        skip_authorization : Bool = false,
      ) : Result | Facet::ServiceError
        existing(db, action_name, domain, doc_type, doc_id, auth_context,
          authorize_path, expected_parents, skip_authorization)
      end

      private def self.existing(
        db : DB::Connection,
        action : String,
        domain : String,
        doc_type : String,
        doc_id : String,
        auth_context : RBAC::AuthContext,
        authorize_path : Array(String)?,
        expected_parents : Array(RowAccess::ParentRef)?,
        skip_authorization : Bool,
      ) : Result | Facet::ServiceError
        if error = class_error(db, action, domain, doc_type, auth_context, authorize_path, skip_authorization)
          return error
        end

        canonical_id = RowAccess.canonical_doc_id(db, domain, doc_type, doc_id)
        if action == "update" && {domain, doc_type} == {"app", "App"}
          if owner_error = App::FieldGuard.validate_ownership(canonical_id, auth_context)
            return owner_error
          end
        end

        locked = RowAccess.lock_chain(db, domain, doc_type, canonical_id)
        return locked if locked.is_a?(Facet::ServiceError)
        chain = locked.as(RowAccess::Chain)
        target = chain.target
        return not_found(domain, doc_type, canonical_id) if target.nil?

        expected = RelationResolver.canonical_parents(db, domain, expected_parents)
        unless RowAccess.parents_match?(chain, expected)
          return not_found(domain, doc_type, canonical_id)
        end

        if error = row_error(db, action, domain, doc_type, canonical_id, auth_context, authorize_path, skip_authorization, target.deleted)
          return error
        end

        if target.deleted
          return Facet::ServiceError.new(410, "Document #{domain}.#{doc_type}##{canonical_id} was already deleted")
        end

        Result.new(doc_id: canonical_id)
      end

      # The class-level gate for one action. Returns a 403 when the caller
      # holds no permission for the doctype at all; nil when the check
      # passes. The caller holds the transaction.
      def self.class_error(
        db : DB::Connection,
        action : String,
        domain : String,
        doc_type : String,
        auth_context : RBAC::AuthContext,
        authorize_path : Array(String)?,
        skip_authorization : Bool,
      ) : Facet::ServiceError?
        return nil if skip_authorization
        return nil unless RBAC::WriteEnforcer.action_denied?(action, domain, doc_type, auth_context, authorize_path)
        forbidden(db, auth_context, action, domain, authorize_path || [doc_type])
      end

      private def self.row_error(
        db : DB::Connection,
        action : String,
        domain : String,
        doc_type : String,
        doc_id : String,
        auth_context : RBAC::AuthContext,
        authorize_path : Array(String)?,
        skip_authorization : Bool,
        target_deleted : Bool,
      ) : Facet::ServiceError?
        return nil if skip_authorization

        authorized = case action
                     when "update"
                       RBAC::WriteEnforcer.authorize_update(db, domain, doc_type, doc_id, auth_context, authorize_path, include_deleted: target_deleted)
                     when "delete"
                       RBAC::WriteEnforcer.authorize_delete(db, domain, doc_type, doc_id, auth_context, authorize_path, include_deleted: target_deleted)
                     else
                       RBAC::WriteEnforcer.authorize_action(db, domain, doc_type, doc_id, action, auth_context, authorize_path, include_deleted: target_deleted)
                     end
        return nil if authorized

        IAM::Helpers.write_layer1_denial_independent(db, auth_context, action, domain, authorize_path || [doc_type])
        not_found(domain, doc_type, doc_id)
      end

      def self.forbidden(
        db : DB::Connection,
        auth_context : RBAC::AuthContext,
        action : String,
        domain : String,
        path : Array(String),
      ) : Facet::ServiceError
        IAM::Helpers.write_layer1_denial_independent(db, auth_context, action, domain, path)
        Facet::ServiceError.new(403, "Forbidden")
      end

      private def self.not_found(domain : String, doc_type : String, doc_id : String) : Facet::ServiceError
        Facet::ServiceError.new(404, "Document #{domain}.#{doc_type}##{doc_id} not found")
      end
    end
  end
end
