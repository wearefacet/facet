# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "spec"
require "json"
require "yaml"
require "file_utils"
require "../../src/doctype/doctype_definition"
require "../../src/doctype/structure"
require "../../src/doctype/validation"
require "../../src/doctype/yaml_helper"

# The seed corpus upgrade gate.
#
# A fresh database always seeds clean — every spec run provisions one, so the
# suite exercises only the fresh-install path. An upgraded database meets the
# new corpus with the definitions the previous release stored, and the boot
# reconcile fails loudly there when a seed drifted without a version bump.
# This spec runs the same confrontation at CI time: it compares the
# working-tree corpus against the latest `v*` release tag — the corpus an
# upgraded database holds — through the same gates the boot uses
# (`DefinitionGate`, `Validation.validate_migrations`).
#
# While the tree is the next release in development, the latest tag is the
# previous release. After a release tag lands, the diff stays empty until the
# corpus changes again.
#
# The old corpus is extracted once per tag with `git show` into
# `tmp/seed_corpus_cache/` (gitignored scratch) and reused across runs. The
# cache key carries the tag's commit, so a moved tag cannot serve stale
# files. CI checkouts fetch with `fetch-depth: 0` so the tags exist.
SEED_UPGRADE_REPO_ROOT = File.expand_path("../..", __DIR__)

SEED_UPGRADE_DEFINITION_NAMES = %w[definition.yaml definition.yml definition.json]

private def seed_upgrade_git(args : Array(String)) : String
  output = IO::Memory.new
  error = IO::Memory.new
  status = Process.run("git", args, chdir: SEED_UPGRADE_REPO_ROOT, output: output, error: error)
  unless status.success?
    raise "git #{args.join(" ")} failed: #{error.to_s.strip}"
  end
  output.to_s
end

private def seed_upgrade_latest_tag : String
  tags = seed_upgrade_git(["tag", "--list", "v*", "--sort=-v:refname"])
    .lines.map(&.strip).reject(&.empty?)
  if tags.empty?
    raise "no v* release tag found — the seed-upgrade gate compares against " \
          "the latest release tag (CI checkouts need fetch-depth: 0; " \
          "a local shallow clone needs `git fetch --tags`)"
  end
  tags.first
end

private def seed_upgrade_corpus_root(tag : String) : String
  commit = seed_upgrade_git(["rev-parse", "#{tag}^{commit}"]).strip
  cache = File.join(SEED_UPGRADE_REPO_ROOT, "tmp", "seed_corpus_cache", "#{tag}-#{commit}")
  return cache if Dir.exists?(File.join(cache, "data", "seeds"))

  # Build in a pid-suffixed directory and publish with one rename, so a
  # concurrent suite worker never reads a half-written cache.
  partial = "#{cache}.#{Process.pid}"
  files = seed_upgrade_git(["ls-tree", "-r", "--name-only", tag, "--", "data/seeds"])
    .lines.map(&.strip).reject(&.empty?)
  files.each do |path|
    dest = File.join(partial, path)
    Dir.mkdir_p(File.dirname(dest))
    File.write(dest, seed_upgrade_git(["show", "#{tag}:#{path}"]))
  end
  begin
    File.rename(partial, cache)
  rescue File::Error
    # Another worker published the same tag cache first — its copy serves.
  end
  FileUtils.rm_r(partial) if Dir.exists?(partial)
  cache
end

private def seed_upgrade_seed_dirs(root : String) : Array(String)
  Dir.glob(File.join(root, "data", "seeds", "*"))
    .select { |path| File.directory?(path) && !seed_upgrade_definition_path(root, File.basename(path)).nil? }
    .map { |path| File.basename(path) }
    .sort!
end

private def seed_upgrade_definition_path(root : String, dir_name : String) : String?
  SEED_UPGRADE_DEFINITION_NAMES.each do |name|
    path = File.join(root, "data", "seeds", dir_name, name)
    return path if File.exists?(path)
  end
  nil
end

private def seed_upgrade_script_path(root : String, dir_name : String) : String
  File.join(root, "data", "seeds", dir_name, "script.lua")
end

# Loads a seed definition as JSON, injecting the script — the same shape
# `Doctype::Seed.canonical_definition` produces.
private def seed_upgrade_load_content(root : String, dir_name : String) : String?
  path = seed_upgrade_definition_path(root, dir_name)
  return nil if path.nil?

  raw = File.read(path)
  body = case File.extname(path)
         when ".yml", ".yaml"
           Facet::Doctype::YamlHelper.to_json_any(YAML.parse(raw)).to_json
         else
           raw
         end

  script_path = seed_upgrade_script_path(root, dir_name)
  return body unless File.exists?(script_path)

  parsed = JSON.parse(body).as_h
  parsed["script"] = JSON::Any.new(File.read(script_path))
  parsed.to_json
end

private def seed_upgrade_parse(content : String) : Facet::Doctype::DoctypeDefinition?
  Facet::Doctype::DoctypeDefinition.from_json(content)
rescue ArgumentError
  nil
end

# Mirrors `Seed.reconcile_body`: at the stored version the seed's `migrations`
# map is stripped before the same-version guards run (B-301 carries the
# stored map instead).
private def seed_upgrade_strip_migrations(content : String) : String
  body = JSON.parse(content).as_h
  return content unless body.has_key?("migrations")

  stripped = body.dup
  stripped.delete("migrations")
  stripped.to_json
end

# Mirror of the private `Seed::GATE_EXEMPT_SEEDS` — keep the lists in step.
private def seed_upgrade_exempt?(dir : String) : Bool
  ["core.DocType", "core.Domain", "core.DomainGrant"].includes?(dir)
end

private def seed_upgrade_same_version_violations(
  dir : String,
  old_defn : Facet::Doctype::DoctypeDefinition,
  new_content : String,
) : Array(String)
  stripped = seed_upgrade_parse(seed_upgrade_strip_migrations(new_content))
  return [] of String if stripped.nil?

  gate = Facet::Doctype::DefinitionGate.same_version_violations(old_defn, stripped, is_breaking: false, force: false)
  return [] of String if gate.nil?

  notes = Facet::Doctype::DefinitionGate.render(gate, Facet::Doctype::DefinitionGate::Style::Update)
  return [] of String if notes.empty?

  note = if seed_upgrade_exempt?(dir)
           " (gate-exempt seed: the boot writes this raw with no gate and no " \
           "document migration — a data migration is a manual step)"
         else
           ""
         end
  notes.map { |message| "#{dir}: #{message}#{note}" }
end

private def seed_upgrade_dir_violations(
  old_root : String,
  new_root : String,
  dir : String,
) : Array(String)
  old_content = seed_upgrade_load_content(old_root, dir)
  new_content = seed_upgrade_load_content(new_root, dir)
  return [] of String if old_content.nil? || new_content.nil?

  old_defn = seed_upgrade_parse(old_content)
  # An old seed the current struct cannot parse starts no comparison — the
  # exempt bootstrap seeds are the only unparseable ones today (`core.Domain`
  # carries the unregistered `any` field type).
  return [] of String if old_defn.nil?

  new_defn = seed_upgrade_parse(new_content)
  if new_defn.nil?
    return ["#{dir}: seed no longer parses as a DoctypeDefinition — the boot " \
            "reconcile would crash before any gate can speak"]
  end

  # No drift once both sides round-trip through the struct — the boot's
  # no-op decision (`Seed.struct_equal?`) writes nothing.
  return [] of String if old_defn.to_json == new_defn.to_json

  old_version = old_defn.schema_version
  new_version = new_defn.schema_version

  if new_version == old_version
    return seed_upgrade_same_version_violations(dir, old_defn, new_content)
  end

  violations = [] of String
  Facet::Doctype::DefinitionGate.version_violations(old_version, new_version).each do |message|
    violations << "#{dir} (v#{old_version} → v#{new_version}): #{message}"
  end

  # A breaking bump must carry a migration entry per version gap from the
  # stored version — the same check `Doctype::Update` applies at boot.
  migration_errors = [] of Facet::ValidationError
  Facet::Doctype::Validation.validate_migrations(new_defn, migration_errors, old_version)
  migration_errors.each do |error|
    violations << "#{dir} (v#{old_version} → v#{new_version}): #{error.message}"
  end
  violations
end

module Facet::Doctype
  describe "Doctype::Seed corpus upgrade gate" do
    it "keeps the corpus evolvable from the latest release tag through the version gate" do
      tag = seed_upgrade_latest_tag
      old_root = seed_upgrade_corpus_root(tag)
      new_root = SEED_UPGRADE_REPO_ROOT

      old_dirs = seed_upgrade_seed_dirs(old_root)
      new_dirs = seed_upgrade_seed_dirs(new_root)
      violations = [] of String

      (old_dirs - new_dirs).each do |dir|
        violations << "#{dir}: seed directory removed since #{tag} — system " \
                      "doctypes are never unseeded; the stored definition would " \
                      "stop being managed"
      end

      (old_dirs & new_dirs).each do |dir|
        violations.concat(seed_upgrade_dir_violations(old_root, new_root, dir))
      end

      violations.should be_empty,
        "seed corpus does not upgrade cleanly from #{tag} — the boot reconcile " \
        "would reject it on an upgraded database:\n  #{violations.join("\n  ")}"
    end
  end
end
