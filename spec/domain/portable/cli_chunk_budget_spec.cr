# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../../spec_helper"
require "json"

require "../../../src/domain/portable/cli"

private def run_chunk_cli_child(args : Array(String)) : {Int32, String}
  stdout_io = IO::Memory.new
  stderr_io = IO::Memory.new
  status = Process.run(
    Process.executable_path.not_nil!,
    ["--example", ".run_import"],
    env: {"FACET_CLI_CHUNK_ARGS" => args.to_json},
    output: stdout_io,
    error: stderr_io,
  )
  {status.exit_code, stderr_io.to_s}
end

if child_args = ENV["FACET_CLI_CHUNK_ARGS"]?
  exit Facet::Domain::Portable::CLI.run_import(Array(String).from_json(child_args))
end

describe "portable CLI chunk budgets" do
  it "refuses zero, negative, and excessive row and byte chunk sizes" do
    cases = [
      {["bundle", "--chunk-size", "0"], "--chunk-size must be greater than zero"},
      {["bundle", "--chunk-size", "-1"], "--chunk-size must be greater than zero"},
      {["bundle", "--chunk-size", "50001"], "--chunk-size must not exceed 50000"},
      {["bundle", "--chunk-bytes", "0"], "--chunk-bytes must be greater than zero"},
      {["bundle", "--chunk-bytes", "-1"], "--chunk-bytes must be greater than zero"},
      {["bundle", "--chunk-bytes", "67108865"], "--chunk-bytes must not exceed 67108864"},
    ]

    cases.each do |args, message|
      code, stderr = run_chunk_cli_child(args)
      code.should eq(1), "args=#{args} stderr=#{stderr}"
      stderr.should contain(message)
      stderr.should_not contain("Unhandled exception")
    end
  end
end
