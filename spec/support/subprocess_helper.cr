# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

# ── Child-process spec runner ───────────────────────────────────────────────
#
# Some CLI specs re-enter this spec binary through a child process and inspect
# its exit code and output. All children start before any wait, so their
# binary startup overlaps, and each captures to temp files — a pipe buffer
# can fill and deadlock a chatty child.

# Exits a spec child without running the suite's `at_exit` hook, which would
# otherwise rebuild the shared template database in the child.
def exit_spec_child(child_exit_status : Int32) : NoReturn
  STDOUT.flush
  STDERR.flush
  Process.exit(child_exit_status)
end

# Runs this spec binary in one child process per env map, each filtered to
# *example*. Returns `{exit_code, stdout, stderr}` in the order of *envs*.
def run_spec_children(
  example : String,
  envs : Array(Hash(String, String)),
) : Array({Int32, String, String})
  started = envs.map do |env|
    out_path = File.tempname("facet-spec", ".out")
    err_path = File.tempname("facet-spec", ".err")
    out_file = File.open(out_path, "w")
    err_file = File.open(err_path, "w")
    proc = Process.new(
      Process.executable_path.not_nil!,
      ["--example", example],
      env: env,
      output: out_file,
      error: err_file,
    )
    {proc, out_file, err_file, out_path, err_path}
  end
  started.map do |proc, out_file, err_file, out_path, err_path|
    status = proc.wait
    out_file.close
    err_file.close
    result = {status.exit_code, File.read(out_path), File.read(err_path)}
    File.delete(out_path) rescue nil
    File.delete(err_path) rescue nil
    result
  end
end

# Runs one child process; returns its `{exit_code, stdout, stderr}`.
def run_spec_child(example : String, env : Hash(String, String)) : {Int32, String, String}
  run_spec_children(example, [env]).first
end
