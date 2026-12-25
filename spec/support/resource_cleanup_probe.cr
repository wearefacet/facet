# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

# Counts the two database cleanup steps for the resource acceptance specs.
module SpecResourceCleanupProbe
  @@truncate_count = 0
  @@index_reset_count = 0
  @@suite_setup_count = 0
  @@suite_setup_active = false
  @@suite_teardown_count = 0

  def self.reset! : Nil
    @@truncate_count = 0
    @@index_reset_count = 0
  end

  def self.record_suite_setup : Nil
    @@suite_setup_count += 1
    @@suite_setup_active = SpecResourceContext.current.try(&.suite?) || false
  end

  def self.record_suite_teardown : Nil
    @@suite_teardown_count += 1
  end

  def self.record_truncate : Nil
    @@truncate_count += 1
  end

  def self.record_index_reset : Nil
    @@index_reset_count += 1
  end

  def self.truncate_count : Int32
    @@truncate_count
  end

  def self.index_reset_count : Int32
    @@index_reset_count
  end

  def self.suite_setup_count : Int32
    @@suite_setup_count
  end

  def self.suite_setup_active? : Bool
    @@suite_setup_active
  end

  def self.suite_teardown_count : Int32
    @@suite_teardown_count
  end
end
