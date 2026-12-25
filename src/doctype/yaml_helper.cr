# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "yaml"
require "../util/yaml_json"

module Facet
  module Doctype
    module YamlHelper
      # Converts a YAML::Any node into the equivalent JSON::Any structure.
      # This allows us to reuse all existing from_json(JSON::Any) logic
      # when parsing YAML definition files. Delegates to
      # `Util::YamlJson` in strict-key mode: a YAML 1.1 boolean-coerced
      # key raises `ArgumentError` instead of being dropped.
      def self.to_json_any(yaml : YAML::Any) : JSON::Any
        Util::YamlJson.to_json_any(yaml, strict_keys: true)
      end
    end

    # Emits a `from_yaml` entrypoint for the enclosing struct or class.
    # Every YAML definition entrypoint parses the raw string, converts the
    # node with `YamlHelper.to_json_any`, and delegates to the type's
    # `from_json(JSON::Any)`. Expand it inside each definition type that
    # accepts YAML. Lives at the `Doctype` level — macro lookup walks the
    # lexical scope chain, and sibling modules are not searched.
    macro yaml_entrypoint
      # Parse from a raw YAML string.
      def self.from_yaml(string : String) : self
        yaml = YAML.parse(string)
        from_json(YamlHelper.to_json_any(yaml))
      end
    end
  end
end
