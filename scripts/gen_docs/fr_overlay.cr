# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd
#
# French overlay for the generated reference pages. Each generator writes the
# English page under site-docs/src/content/docs/reference/ and the French page
# under site-docs/src/content/docs/fr/reference/. The French prose lives in
# per-page JSON files under scripts/gen_docs/fr_overlay/<page>.json. Every
# lookup is required: a missing or empty entry stops generation instead of
# silently publishing English prose. The Node generators use the same contract
# through fr_overlay.mjs.
#
# Style rules live in doc/site-docs-fr-style.md: meaning-first translation,
# the glossary there, typographic apostrophe (’), non-breaking space (U+00A0)
# before : ; ! ?, vous-form. Cell values (key names, types, defaults) stay
# verbatim English; only prose and column headers translate.

require "json"

module GenDocs::FrOverlay
  extend self

  DIR = File.join(__DIR__, "fr_overlay")

  private def data(page : String) : Hash(String, JSON::Any)
    path = File.join(DIR, "#{page}.json")
    raise "missing French overlay file: #{path}" unless File.exists?(path)
    data = JSON.parse(File.read(path)).as_h?
    raise "French overlay is not an object: #{path}" unless data
    data
  end

  # Returns the required French text for `page`/`key`.
  def fetch(page : String, key : String) : String
    value = data(page)[key]?.try(&.as_s?)
    if value.nil? || value.strip.empty?
      raise "missing or empty French overlay entry: #{page}.json:#{key}"
    end
    value
  end

  # Checks every key a generator needs before either locale is written.
  def validate(page : String, keys : Array(String)) : Nil
    overlay = data(page)
    missing = keys.uniq.select do |key|
      value = overlay[key]?.try(&.as_s?)
      value.nil? || value.strip.empty?
    end
    unless missing.empty?
      raise "missing or empty French overlay entries for #{page}.json: #{missing.join(", ")}"
    end
  end
end
