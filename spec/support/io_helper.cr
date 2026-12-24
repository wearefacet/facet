# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "c/unistd"

# Reopens the `dup` binding missing from `c/unistd` so the original
# `STDOUT.fd` target can be saved before the redirect.
lib LibC
  fun dup(fd : Int) : Int
end

# Redirects STDOUT to `/dev/null` for the duration of the block, then
# restores it. Used around CLI subcommand calls (`Artifact::ReconcileCLI`,
# `Artifact::PruneCLI`, `Artifact::RevokeCLI`) whose `puts` progress output
# would otherwise pollute spec output.
#
# The redirect targets `STDOUT.fd` — not fd 1 — because the Crystal runtime
# duplicates fd 1 at startup when stdout is a TTY, so `STDOUT.fd` may differ
# from 1. All writes through `STDOUT` (and the bare `puts` helper) follow
# the redirected descriptor, including buffered ones, because `sync` or
# `flush_on_newline` is enabled on `STDOUT` in both TTY and piped modes.
# Captures STDOUT during the block and returns the captured text.
def capture_stdout(&) : String
  STDOUT.flush
  saved_fd = LibC.dup(STDOUT.fd)
  path = File.tempname("spec_email", ".txt")
  file = File.open(path, "w")
  LibC.dup2(file.fd, STDOUT.fd)
  begin
    yield
    STDOUT.flush
  ensure
    LibC.dup2(saved_fd, STDOUT.fd)
    LibC.close(saved_fd)
    file.close
  end
  body = File.read(path)
  File.delete(path) rescue nil
  body
end

def silence_stdout(&) : Nil
  STDOUT.flush
  saved_fd = LibC.dup(STDOUT.fd)
  raise IO::Error.new("dup(STDOUT.fd) failed") if saved_fd < 0

  null = File.open(File::NULL, "w")
  LibC.dup2(null.fd, STDOUT.fd)
  begin
    yield
  ensure
    LibC.dup2(saved_fd, STDOUT.fd)
    LibC.close(saved_fd)
    null.close
  end
end

# ── Quiet spec output ────────────────────────────────────────────────────
#
# The suite prints only the spec runner's dots and summary. Every other
# write to STDOUT — migrations, seeds, CLI progress, the dev mail adapter,
# and any child process inheriting fd 1 — goes to `/dev/null`. The runner
# keeps a private descriptor on the original stdout for its reporter.
#
# `capture_stdout` and `silence_stdout` keep working: they copy and
# re-point `STDOUT.fd` around their block, so a capture still sees the
# writes the guard hides from the run.
#
# Set `SPEC_SHOW_STDOUT=1` to bypass the guard while debugging.
module Spec
  # Reopened so the quiet-output guard can retarget the reporter.
  class CLI
    def output_io=(io : IO) : Nil
      @stdout = io
    end
  end

  # :nodoc:
  abstract class Formatter
    def output_io=(io : IO) : Nil
      @io = io
    end
  end
end

# Child-process specs re-enter this binary and capture its STDOUT, so the
# quiet guard must not run in those helpers.
private CHILD_SPEC_ENV_KEYS = %w[
  FACET_PARSE_CHILD
  FACET_CLI_EXPORT_CHILD
  FACET_CLI_IMPORT_CHILD
  FACET_CLI_CHUNK_ARGS
]

private def install_quiet_spec_output : Nil
  return if ENV["SPEC_SHOW_STDOUT"]? == "1"
  return if CHILD_SPEC_ENV_KEYS.any? { |key| ENV[key]? }

  STDOUT.flush
  saved_fd = LibC.dup(STDOUT.fd)
  raise IO::Error.new("dup(STDOUT.fd) failed") if saved_fd < 0
  real_stdout = IO::FileDescriptor.new(saved_fd, close_on_finalize: false)
  # The runtime only flushes STDOUT and STDERR at exit, not this duplicate.
  # Without sync, the reporter's last buffer (and the summary) is lost.
  real_stdout.sync = true

  null = File.open(File::NULL, "w")
  # The runtime may duplicate fd 1 for `STDOUT` when stdout is a TTY.
  LibC.dup2(null.fd, 1) unless STDOUT.fd == 1
  LibC.dup2(null.fd, STDOUT.fd)
  null.close

  Spec.cli.output_io = real_stdout
  Spec.cli.formatters.each(&.output_io = real_stdout)
end

install_quiet_spec_output
