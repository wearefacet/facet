# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "option_parser"
require "json"
require "pg"
require "../database"
require "../error"
require "../util/script_helpers"
require "../util/time_helper"
require "./api_key"

module Facet
  module IAM
    # CLI subcommand for issuing a user-owned API key without the browser
    # flow: `facet keys:create <email> --role <role>`.
    #
    # An agent (a cloud sandbox, a container, an SSH session) cannot open
    # the OAuth consent screen, and `dev:install` already shells into the
    # backend container. This command gives that shell one step to mint a
    # key for a known account. It is allowed in production on purpose: a
    # person who can run commands in the backend container already controls
    # the database, so the guard here is not access control — it is the
    # same service checks the HTTP route applies (role assigned to the
    # account, role live, `api` connectivity) plus the `api_key_created`
    # audit event, which names the account, the role, and the `Source=cli`
    # stamp. See `ApiKey.issue`.
    #
    # Usage:
    #   facet keys:create <email> --role <role> [--name <name>]
    #                      [--expires <ISO-8601 | Nd>] [--json]
    module KeysCLI
      # Default key name, matching the CLI's own issued keys.
      DEFAULT_NAME = "facet-cli"

      # Parsed options for `keys:create`.
      private record CreateOptions,
        email : String,
        role : String,
        name : String,
        expires_raw : String?,
        json : Bool

      # Issues the key and prints it. Returns the process exit code.
      #
      # Output rules: the default output prints the raw key on line 1 —
      # shown exactly once, never logged — and the identifying fields
      # below. `--json` prints one object on stdout and nothing else, so a
      # calling script can parse the whole stream.
      def self.create_key(args : Array(String)) : Int32
        options = parse_create_args(args)
        return 1 if options.nil?

        expires_at = normalize_expiry(options.expires_raw)
        if expires_at == :invalid
          puts "Error: --expires must be an ISO-8601 datetime or a number of days (Nd)."
          return 1
        end
        expires_value = expires_at == :none ? nil : expires_at.as(String)

        if message = ApiKey.name_error(options.name)
          puts "Error: #{message}"
          return 1
        end

        if message = ApiKey.expiry_error(expires_value)
          puts "Error: #{message}"
          return 1
        end

        Database.with_db(:read_write) do |db|
          account = resolve_account(db, options.email)
          if account.nil?
            puts "Error: no active account with the email '#{options.email}'."
            puts "Inspect accounts with 'facet accounts:list'."
            return 1
          end

          if account[:service_account]
            puts "Error: service accounts are operator-managed — an operator issues their keys from the account page."
            puts "Use POST /Api/iam/accounts/:id/keys to issue a key for this service account."
            return 1
          end

          role_id = resolve_role(db, options.role)
          if role_id.nil?
            puts "Error: role not found: #{options.role}"
            puts "Inspect roles with 'facet roles:list'."
            return 1
          end

          result = ApiKey.issue(db, account[:id], role_id, options.name, expires_value, source: "cli")
          case result
          in ApiKey::Created
            print_created(result, account[:email], role_id, options)
            0
          in Facet::ServiceError
            puts "Error (#{result.status}): #{result.message}"
            1
          end
        end
      end

      # ── Output ─────────────────────────────────────────────────────────

      # Default output: the raw key on line 1, then the identifying fields.
      # `--json`: one object, nothing else.
      private def self.print_created(created : ApiKey::Created, email : String, role_id : String, options : CreateOptions) : Nil
        if options.json
          puts({
            "id"             => created.id,
            "key"            => created.key,
            "display_prefix" => created.display_prefix,
            "role"           => role_id,
            "expires_at"     => created.expires_at,
          }.to_json)
          return
        end

        puts created.key
        puts "  email:    #{email}"
        puts "  id:       #{created.id}"
        puts "  role:     #{role_id}"
        puts "  prefix:   #{created.display_prefix}"
        puts "  expires:  #{created.expires_at || "(never)"}"
        puts
        puts "This key is shown once. It is not stored in plaintext and not logged."
      end

      # ── Argument parsing ───────────────────────────────────────────────

      # Parses the `keys:create` argument list. Returns nil (with the error
      # printed) when the arguments are unusable. The email is the only
      # positional; the role is required and rides `--role`.
      private def self.parse_create_args(args : Array(String)) : CreateOptions?
        positionals = [] of String
        post_dash = [] of String
        role : String? = nil
        name : String? = nil
        expires : String? = nil
        json = false
        bad_option : String? = nil

        OptionParser.parse(args) do |parser|
          parser.banner = "Usage: facet keys:create <email> --role <role> [--name <name>] [--expires <ISO-8601 | Nd>] [--json]"

          parser.on("--role ROLE", "Role to pin the key to (id or bare name); required") do |value|
            role = value
          end

          parser.on("--name NAME", "Key name (default: #{DEFAULT_NAME})") do |value|
            name = value
          end

          parser.on("--expires DURATION", "Expiry: ISO-8601 datetime or days from now (Nd)") do |value|
            expires = value
          end

          parser.on("--json", "Print one JSON object on stdout and nothing else") do
            json = true
          end

          parser.on("-h", "--help", "Show help") do
            puts parser
            exit 0
          end

          parser.invalid_option { |opt| bad_option = opt }
          parser.missing_option { |opt| bad_option = opt }
          parser.unknown_args do |pos, after_dash|
            positionals = pos
            post_dash = after_dash
          end
        end

        usage = "Usage: facet keys:create <email> --role <role> [--name <name>] [--expires <ISO-8601 | Nd>] [--json]"
        if bad_option
          puts "Error: unknown or incomplete option '#{bad_option}'."
          puts usage
          return nil
        end

        if stray = post_dash.first?
          puts "Error: unexpected argument '#{stray}' after '--'."
          puts usage
          return nil
        end

        if positionals.size > 1
          puts "Error: unexpected argument '#{positionals[1]}'."
          puts "The email is the only positional argument. Pass the role with --role."
          puts usage
          return nil
        end

        email = positionals.first?.try(&.strip) || ""
        if email.empty?
          puts "Error: an email address is required."
          puts usage
          return nil
        end

        clean_role = role.try(&.strip) || ""
        if clean_role.empty?
          puts "Error: --role is required."
          puts usage
          return nil
        end

        CreateOptions.new(
          email: email,
          role: clean_role,
          name: name.try(&.strip) || DEFAULT_NAME,
          expires_raw: expires.try(&.strip).presence,
          json: json,
        )
      end

      # Resolves `--expires`: `Nd` becomes now plus N days (UTC RFC-3339),
      # anything else is read as an ISO-8601 datetime and normalized to
      # UTC. `:none` when the flag is absent, `:invalid` when the value
      # parses as neither form. The future check itself runs in
      # `ApiKey.expiry_error`, the same rule the HTTP route applies.
      private def self.normalize_expiry(raw : String?) : String | Symbol
        return :none if raw.nil? || raw.empty?

        if match = /\A(\d+)d\z/i.match(raw)
          days = match[1].to_i
          return (Time.utc + days.days).to_rfc3339
        end

        normalized = Util::TimeHelper.to_utc_rfc3339(raw)
        normalized.nil? ? :invalid : normalized
      end

      # ── Resolution ─────────────────────────────────────────────────────

      # Resolves an email to the live, active account. A pending or
      # disabled account must not receive keys. The row carries the
      # `service_account` flag so the command can refuse service accounts
      # before calling `ApiKey.issue`.
      private def self.resolve_account(db : DB::Connection, email : String) : NamedTuple(id: String, email: String, service_account: Bool)?
        db.query_one?(
          <<-SQL,
            SELECT id, content->>'email', COALESCE(content->>'service_account' = 'true', false)
            FROM projections
            WHERE domain = 'iam' AND doc_type = 'Account'
              AND deleted_at IS NULL
              AND content->>'status' = 'active'
              AND LOWER(content->>'email') = LOWER($1)
          SQL
          email
        ) do |rs|
          {id: rs.read(String), email: rs.read(String?) || email, service_account: rs.read(Bool)}
        end
      end

      # Resolves a role argument to its projection id. Tries the qualified
      # id (`iam.Roles.admin`) first, then the bare name (`admin`) — the
      # same rule `roles:add` applies.
      private def self.resolve_role(db : DB::Connection, role_arg : String) : String?
        db.query_one?(
          <<-SQL,
            SELECT id
            FROM projections
            WHERE domain = 'iam' AND doc_type = 'Roles'
              AND deleted_at IS NULL
              AND (id = $1 OR content->>'name' = $1)
          SQL
          role_arg,
          as: String
        )
      end
    end
  end
end
