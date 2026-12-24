# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "../error"
require "./handler"

module Facet
  module Jobs
    # One expected failure: a deterministic user-facing rejection. The
    # transaction rolled back — nothing applied. `details` carries the
    # structured `ValidationError`s when the refusal has them (a schema or
    # authoring gate names each offending field); the status route surfaces
    # them next to the message.
    record ExpectedFailure, message : String, details : Array(Facet::ValidationError)? = nil do
      # The expected-failure job result payload: the `expected` marker the
      # status route maps away, plus the structured `details` for the status
      # route. The marker is internal — the status route drops it.
      def result_json : JSON::Any
        body = {"expected" => JSON::Any.new(true)} of String => JSON::Any
        if serialized = details_json
          body["details"] = serialized
        end
        JSON.parse(body.to_json)
      end

      # The structured validation details as JSON, or `nil` when absent or
      # empty.
      def details_json : JSON::Any?
        current = details
        return nil if current.nil? || current.empty?
        JSON.parse(current.to_json)
      end

      # Adds `error` and the structured `details` (when any) to *detail*.
      def merge_into(detail : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
        detail["error"] = JSON::Any.new(message)
        if serialized = details_json
          detail["details"] = serialized
        end
        detail
      end

      # The terminal `Failed` job result for this failure.
      def failed_result : Handler::Result
        Handler::Result.new(
          status: Handler::Kind::Failed,
          error: message,
          result: result_json,
        )
      end
    end

    # Base class for the one-shot handlers whose failure path is an
    # `ExpectedFailure`: a success outcome emits the completion outcome, a
    # failure outcome emits the failure outcome, and both assemble the
    # `Result` the worker stores.
    abstract class ExpectedFailureHandler < Handler
      # Emits the completion outcome and returns the `Succeeded` result.
      protected def succeed(result : JSON::Any, &emit : -> Nil) : Result
        emit.call
        Result.new(status: Kind::Succeeded, result: result)
      end

      # Emits the failure outcome and returns the `Failed` result with the
      # expected-failure payload.
      protected def fail(failure : ExpectedFailure, &emit : ExpectedFailure -> Nil) : Result
        emit.call(failure)
        failure.failed_result
      end
    end
  end
end
