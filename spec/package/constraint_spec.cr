# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"

require "../../src/package/constraint"

module Facet
  module Package
    describe Constraint do
      describe ".parse_version" do
        it "parses strict triples and rejects malformed versions" do
          # parses a strict major.minor.patch triple
          version = Constraint.parse_version("1.2.0")
          version.major.should eq(1)
          version.minor.should eq(2)
          version.patch.should eq(0)

          # accepts zero segments
          Constraint.parse_version("0.0.0").should eq(Constraint::Version.new(0, 0, 0))

          # refuses two segments
          expect_raises(Package::Error, /invalid version '1\.2'/) do
            Constraint.parse_version("1.2")
          end

          # refuses four segments
          expect_raises(Package::Error, /invalid version '1\.2\.3\.4'/) do
            Constraint.parse_version("1.2.3.4")
          end

          # refuses a pre-release suffix
          expect_raises(Package::Error, /invalid version '1\.2\.0-beta'/) do
            Constraint.parse_version("1.2.0-beta")
          end

          # refuses a leading zero
          expect_raises(Package::Error, /invalid version '01\.2\.0'/) do
            Constraint.parse_version("01.2.0")
          end

          # refuses an empty token
          expect_raises(Package::Error, /invalid version ''/) do
            Constraint.parse_version("")
          end
        end
      end

      describe ".parse" do
        it "parses expressions and rejects empty or unknown operators" do
          # parses the documented space-separated shape
          Constraint.parse(">=0.3.0 <0.5.0").size.should eq(2)

          # parses comma separators
          Constraint.parse(">1.0.0,<=2.0.0").size.should eq(2)

          # accepts every operator
          Constraint.parse(">=1.0.0 <=1.0.0 >1.0.0 <1.0.0 =1.0.0 1.0.0").size.should eq(6)

          # refuses an empty expression
          expect_raises(Package::Error, /empty version range/) do
            Constraint.parse("   ")
          end

          # refuses an unknown operator
          expect_raises(Package::Error, /invalid version '~>1\.2\.0'/) do
            Constraint.parse("~>1.2.0")
          end
        end
      end

      describe ".satisfied?" do
        it "evaluates bounds, ranges, exact equality and malformed input" do
          # matches a lower bound
          Constraint.satisfied?(">=0.3.0", "0.3.0").should be_true
          Constraint.satisfied?(">=0.3.0", "0.2.9").should be_false

          # matches an exclusive upper bound
          Constraint.satisfied?("<0.5.0", "0.4.9").should be_true
          Constraint.satisfied?("<0.5.0", "0.5.0").should be_false

          # matches the documented range
          Constraint.satisfied?(">=0.3.0 <0.5.0", "0.3.0").should be_true
          Constraint.satisfied?(">=0.3.0 <0.5.0", "0.4.7").should be_true
          Constraint.satisfied?(">=0.3.0 <0.5.0", "0.5.0").should be_false
          Constraint.satisfied?(">=0.3.0 <0.5.0", "0.2.7").should be_false

          # matches exact equality with = and the bare form
          Constraint.satisfied?("=1.2.0", "1.2.0").should be_true
          Constraint.satisfied?("=1.2.0", "1.2.1").should be_false
          Constraint.satisfied?("1.2.0", "1.2.0").should be_true
          Constraint.satisfied?("1.2.0", "1.3.0").should be_false

          # requires every comparator to hold
          Constraint.satisfied?(">=0.3.0 <0.5.0", "0.9.0").should be_false

          # returns false on a malformed expression (fail closed)
          Constraint.satisfied?("not-a-range", "1.0.0").should be_false
          Constraint.satisfied?(">=0.3.0", "bad").should be_false

          # compares segment-wise, not lexically
          Constraint.satisfied?(">=0.9.0", "0.10.0").should be_true
          Constraint.satisfied?("<=0.10.0", "0.9.0").should be_true
        end
      end

      describe ".validate!" do
        it "accepts a valid expression and raises with the parse problem" do
          # accepts a valid expression
          Constraint.validate!(">=0.3.0 <0.5.0").should be_nil

          # raises with the parse problem
          expect_raises(Package::Error, /invalid version/) do
            Constraint.validate!(">=0.3")
          end
        end
      end
    end
  end
end
