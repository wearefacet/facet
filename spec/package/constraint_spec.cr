# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"

require "../../src/package/constraint"

module Facet
  module Package
    describe Constraint do
      describe ".parse_version" do
        it "parses a strict major.minor.patch triple" do
          version = Constraint.parse_version("1.2.0")
          version.major.should eq(1)
          version.minor.should eq(2)
          version.patch.should eq(0)
        end

        it "accepts zero segments" do
          Constraint.parse_version("0.0.0").should eq(Constraint::Version.new(0, 0, 0))
        end

        it "refuses two segments" do
          expect_raises(Package::Error, /invalid version '1\.2'/) do
            Constraint.parse_version("1.2")
          end
        end

        it "refuses four segments" do
          expect_raises(Package::Error, /invalid version '1\.2\.3\.4'/) do
            Constraint.parse_version("1.2.3.4")
          end
        end

        it "refuses a pre-release suffix" do
          expect_raises(Package::Error, /invalid version '1\.2\.0-beta'/) do
            Constraint.parse_version("1.2.0-beta")
          end
        end

        it "refuses a leading zero" do
          expect_raises(Package::Error, /invalid version '01\.2\.0'/) do
            Constraint.parse_version("01.2.0")
          end
        end

        it "refuses an empty token" do
          expect_raises(Package::Error, /invalid version ''/) do
            Constraint.parse_version("")
          end
        end
      end

      describe ".parse" do
        it "parses the documented space-separated shape" do
          Constraint.parse(">=0.3.0 <0.5.0").size.should eq(2)
        end

        it "parses comma separators" do
          Constraint.parse(">1.0.0,<=2.0.0").size.should eq(2)
        end

        it "accepts every operator" do
          Constraint.parse(">=1.0.0 <=1.0.0 >1.0.0 <1.0.0 =1.0.0 1.0.0").size.should eq(6)
        end

        it "refuses an empty expression" do
          expect_raises(Package::Error, /empty version range/) do
            Constraint.parse("   ")
          end
        end

        it "refuses an unknown operator" do
          expect_raises(Package::Error, /invalid version '~>1\.2\.0'/) do
            Constraint.parse("~>1.2.0")
          end
        end
      end

      describe ".satisfied?" do
        it "matches a lower bound" do
          Constraint.satisfied?(">=0.3.0", "0.3.0").should be_true
          Constraint.satisfied?(">=0.3.0", "0.2.9").should be_false
        end

        it "matches an exclusive upper bound" do
          Constraint.satisfied?("<0.5.0", "0.4.9").should be_true
          Constraint.satisfied?("<0.5.0", "0.5.0").should be_false
        end

        it "matches the documented range" do
          Constraint.satisfied?(">=0.3.0 <0.5.0", "0.3.0").should be_true
          Constraint.satisfied?(">=0.3.0 <0.5.0", "0.4.7").should be_true
          Constraint.satisfied?(">=0.3.0 <0.5.0", "0.5.0").should be_false
          Constraint.satisfied?(">=0.3.0 <0.5.0", "0.2.7").should be_false
        end

        it "matches exact equality with = and the bare form" do
          Constraint.satisfied?("=1.2.0", "1.2.0").should be_true
          Constraint.satisfied?("=1.2.0", "1.2.1").should be_false
          Constraint.satisfied?("1.2.0", "1.2.0").should be_true
          Constraint.satisfied?("1.2.0", "1.3.0").should be_false
        end

        it "requires every comparator to hold" do
          Constraint.satisfied?(">=0.3.0 <0.5.0", "0.9.0").should be_false
        end

        it "returns false on a malformed expression (fail closed)" do
          Constraint.satisfied?("not-a-range", "1.0.0").should be_false
          Constraint.satisfied?(">=0.3.0", "bad").should be_false
        end

        it "compares segment-wise, not lexically" do
          Constraint.satisfied?(">=0.9.0", "0.10.0").should be_true
          Constraint.satisfied?("<=0.10.0", "0.9.0").should be_true
        end
      end

      describe ".validate!" do
        it "accepts a valid expression" do
          Constraint.validate!(">=0.3.0 <0.5.0").should be_nil
        end

        it "raises with the parse problem" do
          expect_raises(Package::Error, /invalid version/) do
            Constraint.validate!(">=0.3")
          end
        end
      end
    end
  end
end
