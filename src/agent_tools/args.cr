# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "json"
require "../config"
require "./errors"

module Facet
  module AgentTools
    # Shared argument parsers for the agent tool handlers. Each parser reads
    # one key from the raw JSON argument object; an absent key or JSON null
    # counts as absent, and a present wrong-typed value raises `InvalidParams`
    # naming the argument.
    module Args
      extend self

      # Reads the `filters` argument as a key → value object. Absent → empty.
      def filters(args : JSON::Any) : Hash(String, JSON::Any)
        raw = args.as_h?.try(&.["filters"]?)
        return {} of String => JSON::Any if raw.nil? || raw.raw.nil?
        obj = raw.as_h?
        raise InvalidParams.new("Argument 'filters' must be an object", data: AgentTools.invalid_params_data("filters")) unless obj
        obj
      end

      # Reads the `sort` argument as field names. Absent or empty → [default].
      def sort(args : JSON::Any, default : String = "id") : Array(String)
        raw = args.as_h?.try(&.["sort"]?)
        return [default] if raw.nil? || raw.raw.nil?
        arr = raw.as_a?
        raise InvalidParams.new("Argument 'sort' must be an array of field names", data: AgentTools.invalid_params_data("sort")) unless arr
        fields = arr.map do |v|
          s = v.as_s?
          raise InvalidParams.new("Argument 'sort' must contain only strings", data: AgentTools.invalid_params_data("sort")) unless s
          s
        end
        return [default] if fields.empty?
        fields
      end

      # Reads an optional string argument (JSON null counts as absent).
      def optional_string(args : JSON::Any, key : String) : String?
        raw = args.as_h?.try(&.[key]?)
        return nil if raw.nil? || raw.raw.nil?
        str = raw.as_s?
        raise InvalidParams.new("Argument '#{key}' must be a string", data: AgentTools.invalid_params_data(key)) unless str
        str
      end

      # Reads an optional integer argument (JSON null counts as absent).
      def optional_int(args : JSON::Any, key : String) : Int64?
        raw = args.as_h?.try(&.[key]?)
        return nil if raw.nil? || raw.raw.nil?
        num = raw.as_i64?
        raise InvalidParams.new("Argument '#{key}' must be an integer", data: AgentTools.invalid_params_data(key)) unless num
        num
      end

      # Parses the `page` argument. Absent → 1; a value that is not a
      # positive integer raises `InvalidParams`.
      def page(args : JSON::Any) : Int32
        raw = args.as_h?.try(&.["page"]?)
        return 1 if raw.nil? || raw.raw.nil?
        n = int_value(raw)
        raise InvalidParams.new("Argument 'page' must be a positive integer", data: AgentTools.invalid_params_data("page")) unless n && n >= 1
        n
      end

      # Parses `items`, clamped to `mcp.max_result_rows` so a single call can
      # never pull more rows than the governance cap allows.
      def items(args : JSON::Any) : Int32
        raw = args.as_h?.try(&.["items"]?)
        cap = Facet::Config.instance.mcp.max_result_rows
        return cap if raw.nil? || raw.raw.nil?
        n = int_value(raw)
        raise InvalidParams.new("Argument 'items' must be a positive integer", data: AgentTools.invalid_params_data("items")) unless n && n >= 1
        Math.min(n, cap)
      end

      # Reads a JSON value as an integer: an integer number, an integral
      # float, or a numeric string. Any other shape yields nil.
      def int_value(raw : JSON::Any) : Int32?
        case v = raw.raw
        when Int64
          i = v.to_i32
          i == v ? i : nil
        when Float64
          i = v.to_i32
          i == v ? i : nil
        when String
          v.to_i32?
        else
          nil
        end
      end
    end
  end
end
