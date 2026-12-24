# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "spec"

# Raised when an example uses a resource without its required tag.
class SpecResourceTagError < Exception
end

# Holds the resource permission for one example or one suite setup block.
module SpecResourceContext
  class Context
    getter example : Spec::Example?
    getter full_name : String
    getter location : String
    getter all_tags : Set(String)
    getter? suite : Bool

    @active = false
    @database_allowed : Bool
    @redis_allowed : Bool

    def initialize(@example : Spec::Example)
      example = @example.as(Spec::Example)
      @full_name = SpecResourceContext.example_full_name(example)
      @location = "#{example.file}:#{example.line}"
      @all_tags = example.all_tags.dup
      @suite = false
      @database_allowed = @all_tags.includes?("db") || @all_tags.includes?("db_no_cleanup")
      @redis_allowed = @all_tags.includes?("redis")
    end

    private def initialize(
      @full_name : String,
      @location : String,
      @all_tags : Set(String),
      @example : Spec::Example? = nil,
      @suite : Bool = false,
    )
      @database_allowed = @all_tags.includes?("db") || @all_tags.includes?("db_no_cleanup")
      @redis_allowed = @all_tags.includes?("redis")
    end

    # Build the explicit suite context without exposing arbitrary tag construction.
    def self.suite : Context
      new(
        "Suite resource setup",
        "spec/spec_helper.cr:0",
        Set{"db", "redis"},
        suite: true,
      )
    end

    def active? : Bool
      @active
    end

    def active=(value : Bool) : Nil
      @active = value
    end

    def database_allowed? : Bool
      @database_allowed
    end

    def redis_allowed? : Bool
      @redis_allowed
    end

    def database_cleanup? : Bool
      !suite? && @all_tags.includes?("db") && !@all_tags.includes?("db_no_cleanup")
    end
  end

  def self.current : Context?
    Fiber.current.spec_resource_context
  end

  # Runs one example with its own context. The ensure restores the prior context.
  def self.activate(example : Spec::Example, &block : -> T) : T forall T
    activate(Context.new(example)) { block.call }
  end

  # Runs a block with an explicit context. Suite setup uses the same restore rule.
  def self.activate(context : Context, &block : -> T) : T forall T
    fiber = Fiber.current
    previous = fiber.spec_resource_context
    was_active = context.active?
    context.active = true
    fiber.spec_resource_context = context
    begin
      block.call
    ensure
      fiber.spec_resource_context = previous
      context.active = was_active
    end
  end

  # Gives suite setup both resource permissions for one explicit block.
  def self.suite(&block : -> T) : T forall T
    activate(Context.suite) { block.call }
  end

  # Gives a child fiber the context that was current at spawn time.
  # The context active flag still controls later use after the owner exits.
  def self.with_child(context : Context?, &block : -> T) : T forall T
    fiber = Fiber.current
    previous = fiber.spec_resource_context
    fiber.spec_resource_context = context
    begin
      block.call
    ensure
      fiber.spec_resource_context = previous
    end
  end

  # Checks the context before the global cleanup and hygiene hooks run.
  def self.validate_current! : Context
    context = active_context("example setup")
    if context.all_tags.includes?("db") && context.all_tags.includes?("db_no_cleanup")
      raise SpecResourceTagError.new(
        "Resource tags `db` and `db_no_cleanup` cannot be combined.\n" \
        "Example: #{context.full_name}\n" \
        "Location: #{context.location}\n" \
        "Fix: use only one database resource tag."
      )
    end
    context
  end

  def self.database_cleanup? : Bool
    current.try(&.database_cleanup?) || false
  end

  # Checks PostgreSQL permission before a connection or statement starts.
  def self.guard_database! : Nil
    context = active_context("PostgreSQL connection")
    missing_tag!("db", "PostgreSQL connection", context) unless context.database_allowed?
  end

  # Checks Redis permission before a connection or command starts.
  def self.guard_redis! : Nil
    context = active_context("Real Redis connection")
    missing_tag!("redis", "Real Redis connection", context) unless context.redis_allowed?
  end

  def self.example_full_name(example : Spec::Example) : String
    names = [example.description]
    parent = example.parent
    while group = parent.as?(Spec::ExampleGroup)
      names << group.description
      parent = group.parent
    end
    names.reverse.join(" ")
  end

  private def self.active_context(attempted : String) : Context
    context = current
    if context && context.active?
      return context
    end

    name = context.try(&.full_name) || "No active example"
    location = context.try(&.location) || "unknown"
    raise SpecResourceTagError.new(
      "Resource context is not active.\n" \
      "Example: #{name}\n" \
      "Location: #{location}\n" \
      "Attempted: #{attempted}\n" \
      "Fix: run this work inside its owning example or an explicit suite resource context."
    )
  end

  private def self.missing_tag!(tag : String, attempted : String, context : Context?) : Nil
    name = context.try(&.full_name) || "No active example"
    location = context.try(&.location) || "unknown"
    raise SpecResourceTagError.new(
      "Missing resource tag `#{tag}`.\n" \
      "Example: #{name}\n" \
      "Location: #{location}\n" \
      "Attempted: #{attempted}\n" \
      "Fix: add `tags: \"#{tag}\"` to the example or a parent describe."
    )
  end
end

class Fiber
  # The resource context is local to one fiber. Spawn wraps the child block.
  property spec_resource_context : SpecResourceContext::Context?
end
