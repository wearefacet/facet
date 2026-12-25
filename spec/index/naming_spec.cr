# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "digest/sha256"
require "../../src/index"

describe Facet::Index::Naming do
  describe ".index_name" do
    it "generates deterministic, unique, safe and length-bounded names" do
      # generates a deterministic name starting with idx_env_
      name = Facet::Index::Naming.index_name("hr", "Employee", "email", "btree")
      name.should match(/^idx_env_hr_[a-f0-9]+$/)
      # is deterministic (same inputs → same output)
      name.should eq(Facet::Index::Naming.index_name("hr", "Employee", "email", "btree"))

      # generates different names for different field/type combos
      name1 = Facet::Index::Naming.index_name("hr", "Employee", "email", "btree")
      name2 = Facet::Index::Naming.index_name("hr", "Employee", "email", "gin_trgm")
      name1.should_not eq(name2)
      # generates different names for different fields
      name2 = Facet::Index::Naming.index_name("hr", "Employee", "name", "btree")
      name1.should_not eq(name2)
      # generates different names for different domains
      name2 = Facet::Index::Naming.index_name("crm", "Employee", "email", "btree")
      name1.should_not eq(name2)

      # respects the NAMEDATALEN limit of 63 characters
      long_domain = "a-very-long-domain-name-that-exceeds-normal-limits-for-testing"
      long_name = Facet::Index::Naming.index_name(long_domain, "TestDoctype", "a_really_long_field_name_that_goes_on_and_on", "gin_trgm")
      long_name.bytesize.should be <= 63

      # produces only identifier-safe characters in the slug
      Facet::Index::Naming.index_name("hr", "Employee", "email", "btree").should match(/^idx_env_[a-z0-9_]+_[a-f0-9]+$/)
      Facet::Index::Naming.index_name("new-crm", "Employee", "email", "btree").should match(/^idx_env_[a-z0-9_]+_[a-f0-9]+$/)
      Facet::Index::Naming.index_name("core.hr", "Employee", "email", "btree").should match(/^idx_env_[a-z0-9_]+_[a-f0-9]+$/)
      Facet::Index::Naming.index_name("a.b-c", "Employee", "email", "btree").should match(/^idx_env_[a-z0-9_]+_[a-f0-9]+$/)
      Facet::Index::Naming.index_name("MixedCase", "Employee", "email", "btree").should match(/^idx_env_[a-z0-9_]+_[a-f0-9]+$/)
      Facet::Index::Naming.index_name("under_score", "Employee", "email", "btree").should match(/^idx_env_[a-z0-9_]+_[a-f0-9]+$/)

      # sanitises hyphenated domain names (regression for new-crm)
      hyphenated = Facet::Index::Naming.index_name("new-crm", "Deal", "expected_close_date", "btree")
      hyphenated.should match(/^idx_env_new_crm_[a-f0-9]+$/)
      hyphenated.should_not match(/-/)
      # preserves uniqueness across domains that share a sanitised slug
      name1 = Facet::Index::Naming.index_name("new-crm", "Deal", "amount", "btree")
      name2 = Facet::Index::Naming.index_name("new.crm", "Deal", "amount", "btree")
      name1.should_not eq(name2)
    end

    it "bounds the domain slug so a crafted long domain cannot reproduce a short domain's name" do
      # The old scheme truncated the whole name to 63 bytes. A 55-char domain
      # slug pushed the SHA-256 suffix out of the name entirely, so a crafted
      # domain could reproduce a short domain's index name — and, on a later
      # field drop, delete that domain's index. The slug is now bounded so the
      # digest always fits.
      short = Facet::Index::Naming.index_name("abc", "Deal", "amount", "btree")
      digest = Digest::SHA256.hexdigest("abc\0Deal\0amount\0btree")
      crafted = "abc_" + digest[0, 51] # 55 chars — the old truncation boundary
      crafted.size.should eq(55)

      Facet::Index::Naming.index_name(crafted, "Deal", "amount", "btree").should_not eq(short)
      Facet::Index::Naming.index_name(crafted, "Deal", "amount", "btree").bytesize.should be <= 63
    end
  end

  describe ".access_expression" do
    it "builds content, numeric, money and range expressions and rejects unknown types" do
      # returns content->>'field' for simple btree fields
      Facet::Index::Naming.access_expression("email", "btree").should eq("content->>'email'")
      # returns content->'field' for simple gin_jsonb fields
      Facet::Index::Naming.access_expression("tags", "gin_jsonb").should eq("content->'tags'")
      # returns content#>>'{parent,child}' for nested btree fields
      Facet::Index::Naming.access_expression("address.city", "btree").should eq("content#>>'{address,city}'")
      # returns content#>'{parent,child}' for nested gin_jsonb fields
      Facet::Index::Naming.access_expression("metadata.tags", "gin_jsonb").should eq("content#>'{metadata,tags}'")

      # returns jsonb_as_numeric(content->'field') for simple btree_numeric fields
      Facet::Index::Naming.access_expression("age", "btree_numeric").should eq("jsonb_as_numeric(content->'age')")
      # returns jsonb_as_numeric(content#>'{parent,child}') for nested btree_numeric fields
      Facet::Index::Naming.access_expression("profile.age", "btree_numeric").should eq("jsonb_as_numeric(content#>'{profile,age}')")

      # returns a composite (numeric_value, currency_text) for simple btree_money fields
      Facet::Index::Naming.access_expression("price", "btree_money").should eq("facet_money_value_as_numeric(content->'price'), content#>>'{price,currency}'")
      # returns a composite access expression for nested btree_money fields
      Facet::Index::Naming.access_expression("profile.price", "btree_money").should eq("facet_money_value_as_numeric(content#>'{profile,price}'), content#>>'{profile,price,currency}'")
      # returns the currency text extract for simple btree_money_currency fields
      Facet::Index::Naming.access_expression("price", "btree_money_currency").should eq("content#>>'{price,currency}'")
      # returns the currency text extract for nested btree_money_currency fields
      Facet::Index::Naming.access_expression("profile.price", "btree_money_currency").should eq("content#>>'{profile,price,currency}'")

      # builds an facet_tstzrange() expression for gist_tstzrange fields
      Facet::Index::Naming.access_expression("tenure", "gist_tstzrange").should eq("facet_tstzrange(content#>>'{tenure,start}', content#>>'{tenure,end}')")
      # builds a nested facet_tstzrange() expression for nested period fields
      Facet::Index::Naming.access_expression("address.tenure", "gist_tstzrange").should eq("facet_tstzrange(content#>>'{address,tenure,start}', content#>>'{address,tenure,end}')")
      # builds an facet_daterange() expression for gist_daterange fields
      Facet::Index::Naming.access_expression("calendar", "gist_daterange").should eq("facet_daterange(content#>>'{calendar,start}', content#>>'{calendar,end}')")

      # raises for unknown index type
      expect_raises(ArgumentError, "Unknown index type") do
        Facet::Index::Naming.access_expression("field", "unknown_type")
      end
    end
  end

  describe ".where_clause" do
    it "filters by domain, doctype, and non-deleted" do
      clause = Facet::Index::Naming.where_clause("hr", "Employee")
      clause.should eq("domain = 'hr' AND doc_type = 'Employee' AND deleted_at IS NULL")
    end
  end

  describe ".create_index_sql" do
    it "generates CREATE INDEX SQL for every index type and rejects unknown types" do
      # generates CREATE INDEX CONCURRENTLY for btree
      sql = Facet::Index::Naming.create_index_sql("hr", "Employee", "email", "btree")
      sql.should match(/^CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_env_hr_[a-f0-9]+ ON projections USING btree \(\(content->>'email'\)\)/)
      sql.should match(/WHERE domain = 'hr' AND doc_type = 'Employee' AND deleted_at IS NULL$/)

      # generates CREATE INDEX CONCURRENTLY with jsonb_as_numeric for btree_numeric
      sql = Facet::Index::Naming.create_index_sql("hr", "Employee", "age", "btree_numeric")
      sql.should match(/^CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_env_hr_[a-f0-9]+ ON projections USING btree \(\(jsonb_as_numeric\(content->'age'\)\)\)/)
      sql.should match(/WHERE domain = 'hr' AND doc_type = 'Employee' AND deleted_at IS NULL$/)

      # generates CREATE UNIQUE INDEX CONCURRENTLY for unique_btree
      sql = Facet::Index::Naming.create_index_sql("hr", "Employee", "email", "unique_btree")
      sql.should match(/^CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS/)
      sql.should contain("USING btree ((content->>'email'))")

      # generates CREATE INDEX CONCURRENTLY with gin_trgm_ops for gin_trgm
      sql = Facet::Index::Naming.create_index_sql("hr", "Employee", "name", "gin_trgm")
      sql.should contain("USING gin ((content->>'name') gin_trgm_ops)")

      # generates a composite CREATE INDEX for btree_money
      sql = Facet::Index::Naming.create_index_sql("hr", "Employee", "salary", "btree_money")
      sql.should match(/^CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_env_hr_[a-f0-9]+ ON projections USING btree /)
      sql.should contain("((facet_money_value_as_numeric(content->'salary')), (content#>>'{salary,currency}'))")
      sql.should match(/WHERE domain = 'hr' AND doc_type = 'Employee' AND deleted_at IS NULL$/)
      # generates CREATE INDEX for btree_money_currency
      sql = Facet::Index::Naming.create_index_sql("hr", "Employee", "salary", "btree_money_currency")
      sql.should match(/^CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_env_hr_[a-f0-9]+ ON projections USING btree /)
      sql.should contain("(content#>>'{salary,currency}')")
      sql.should match(/WHERE domain = 'hr' AND doc_type = 'Employee' AND deleted_at IS NULL$/)
      # generates a composite CREATE INDEX for a nested btree_money field
      Facet::Index::Naming.create_index_sql("hr", "Employee", "profile.salary", "btree_money").should contain("((facet_money_value_as_numeric(content#>'{profile,salary}')), (content#>>'{profile,salary,currency}'))")

      # generates CREATE INDEX CONCURRENTLY with jsonb_ops for gin_jsonb
      sql = Facet::Index::Naming.create_index_sql("hr", "Employee", "tags", "gin_jsonb")
      sql.should contain("USING gin ((content->'tags') jsonb_ops)")

      # generates CREATE INDEX CONCURRENTLY USING gist for gist_tstzrange
      sql = Facet::Index::Naming.create_index_sql("hr", "Employee", "tenure", "gist_tstzrange")
      sql.should match(/^CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_env_hr_/)
      sql.should contain("USING gist ((facet_tstzrange(content#>>'{tenure,start}', content#>>'{tenure,end}')))")
      sql.should contain("WHERE domain = 'hr' AND doc_type = 'Employee' AND deleted_at IS NULL")

      # generates CREATE INDEX CONCURRENTLY USING gist for gist_daterange
      sql = Facet::Index::Naming.create_index_sql("hr", "Employee", "calendar", "gist_daterange")
      sql.should contain("USING gist ((facet_daterange(content#>>'{calendar,start}', content#>>'{calendar,end}')))")

      # raises for unknown index type
      expect_raises(ArgumentError, "Unknown index type") do
        Facet::Index::Naming.create_index_sql("hr", "Employee", "field", "unknown")
      end

      # A hyphenated domain name must produce a valid unquoted PostgreSQL
      # identifier — `CREATE INDEX` with a `-` in the index name raises a
      # syntax error. See the drop_index_sql spec for the cleanup path.
      # sanitises hyphenated domains in CREATE INDEX SQL
      sql = Facet::Index::Naming.create_index_sql("new-crm", "Deal", "expected_close_date", "btree")
      sql.should match(/^CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_env_new_crm_[a-f0-9]+ ON projections/)
      # No stray hyphens in the identifier portion.
      sql[/(?:IF NOT EXISTS ).+ ON projections/].should_not match(/-/)
    end
  end

  describe ".drop_index_sql" do
    it "generates DROP INDEX SQL and sanitises hyphenated domains" do
      # generates DROP INDEX CONCURRENTLY IF EXISTS
      sql = Facet::Index::Naming.drop_index_sql("hr", "Employee", "email", "btree")
      sql.should match(/^DROP INDEX CONCURRENTLY IF EXISTS idx_env_hr_[a-f0-9]+$/)

      # A domain with a hyphen must produce a usable identifier — PG parses
      # `idx_env_new-crm_<hex>` as the identifier `idx_env_new` followed by
      # the stray token `-crm_<hex>`, raising a syntax error.
      # sanitises hyphenated domains in DROP INDEX SQL
      sql = Facet::Index::Naming.drop_index_sql("new-crm", "Deal", "expected_close_date", "btree")
      sql.should match(/^DROP INDEX CONCURRENTLY IF EXISTS idx_env_new_crm_[a-f0-9]+$/)
      # No stray hyphens in the identifier (the SQL keyword prefix is separate).
      sql[/(?:IF EXISTS ).+$/].should_not match(/-/)
    end
  end
end
