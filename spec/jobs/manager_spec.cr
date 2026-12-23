# SPDX-License-Identifier: BUSL-1.1
# Copyright (c) 2026 Amplitude Solutions Ltd

require "../spec_helper"
require "json"
require "yaml"
require "../../src/jobs"

# Minimal valid config YAML. `jobs_section` adds the `jobs:` block.
private def parse_config(jobs_section : String) : Facet::Config
  Facet::Config.from_yaml_node(YAML.parse(<<-YAML
    host: "localhost:3000"
    artifact_base_url: "http://localhost:3001"
    artifact_grant_secret: "spec-grant-secret"
    artifact:
      storage:
        type: filesystem
        directory: tmp/uploads/test/store
    event:
      url: "redis://localhost:6379/15"
    secrets:
      master_key: "j6v38U28kkx2TJnNc1azCe1PMsUt8IGoGV7GLRv1exk="
    #{jobs_section}
    YAML
  ))
end

private def job_row(db : DB::Connection, id : String)
  db.query_one?("SELECT status, attempts FROM background_jobs WHERE id = $1", id) do |rs|
    {status: rs.read(String), attempts: rs.read(Int32)}
  end
end

# Installs the manager singleton for `after_each` cleanup.
private def new_manager(config : Facet::Config::JobsConfig) : Facet::Jobs::Manager
  manager = Facet::Jobs::Manager.new(config)
  Facet::Jobs::Manager.instance = manager
  manager
end

# Dispatch-table probe; `execute` never runs.
private class ProbeHandler < Facet::Jobs::Handler
  def execute(job : Facet::Jobs::Job) : Facet::Jobs::Handler::Result
    Result.new(status: Kind::Succeeded)
  end
end

module Facet
  module Jobs
    # DB examples clean `background_jobs` inline; global truncation omits it.
    describe Manager do
      before_each do
        Manager.reset!
      end

      after_each do
        # Stop and await the worker before clearing the singleton.
        worker = Manager.instance.try(&.worker)
        Manager.instance.try(&.stop)
        if worker
          wait_for { worker.loop_fiber.try(&.dead?) == true }
        end
        Manager.reset!
      end

      describe "config parsing" do
        it "parses jobs keys and applies absent and empty defaults" do
          # Case: parses every jobs: key
          config = parse_config(<<-YAML
            jobs:
              poll_interval_s: 1.5
              lease_ttl_s: 30
              batch: 8
              sweep_interval_s: 10.0
              retention_days: 7
              enabled: false
            YAML
          )
          jobs = config.jobs
          jobs.poll_interval_s.should eq 1.5
          jobs.lease_ttl_s.should eq 30
          jobs.batch.should eq 8
          jobs.sweep_interval_s.should eq 10.0
          jobs.retention_days.should eq 7
          jobs.enabled.should be_false
          # Case: applies defaults when the jobs: section is absent
          config = parse_config("")
          jobs = config.jobs
          jobs.poll_interval_s.should eq 5.0
          jobs.lease_ttl_s.should eq 60
          jobs.batch.should eq 32
          jobs.sweep_interval_s.should eq 30.0
          jobs.retention_days.should eq 30
          jobs.enabled.should be_true
          # Case: applies defaults when the jobs: section is empty
          config = parse_config("jobs: {}")
          jobs = config.jobs
          jobs.poll_interval_s.should eq 5.0
          jobs.lease_ttl_s.should eq 60
          jobs.batch.should eq 32
          jobs.sweep_interval_s.should eq 30.0
          jobs.retention_days.should eq 30
          jobs.enabled.should be_true
        end
      end

      describe ".instance / .reset!" do
        it "installs and clears the singleton" do
          manager = new_manager(Config::JobsConfig.new(enabled: false))
          Manager.instance.should eq manager
          Manager.reset!
          Manager.instance.should be_nil
        end
      end

      describe "#start / #stop when disabled" do
        it "does not start or stop a worker when disabled" do
          # Case: does not start the worker when disabled
          manager = new_manager(Config::JobsConfig.new(enabled: false))
          manager.start
          manager.worker.should be_nil
          # Case: stop is safe without start and when disabled
          Manager.reset!
          manager = new_manager(Config::JobsConfig.new(enabled: false))
          manager.stop
          manager.worker.should be_nil
        end
      end

      describe "#start / #stop when enabled", tags: ["db", "redis"] do
        it "starts, keeps start idempotent, stops and restarts the worker" do
          # starts the worker when enabled and keeps start idempotent
          # Case: starts the worker when enabled
          with_db(&.exec("DELETE FROM background_jobs"))
          manager = new_manager(Config::JobsConfig.new(enabled: true, poll_interval_s: 0.05))
          manager.start
          worker = manager.worker
          worker.should_not be_nil
          worker.not_nil!.running?.should be_true
          manager.stop
          wait_for { worker.not_nil!.loop_fiber.try(&.dead?) == true }
          Manager.reset!
          # Case: start is idempotent
          with_db(&.exec("DELETE FROM background_jobs"))
          manager = new_manager(Config::JobsConfig.new(enabled: true))
          manager.start
          worker = manager.worker
          manager.start
          manager.worker.should eq worker

          # stops and restarts the worker
          worker = Manager.instance.try(&.worker)
          Manager.instance.try(&.stop)
          if worker
            wait_for { worker.loop_fiber.try(&.dead?) == true }
          end
          Manager.reset!
          # Case: stop makes the worker stop running
          with_db(&.exec("DELETE FROM background_jobs"))
          manager = new_manager(Config::JobsConfig.new(enabled: true))
          manager.start
          worker = manager.worker.not_nil!
          manager.stop
          worker.running?.should be_false
          wait_for { worker.loop_fiber.try(&.dead?) == true }
          Manager.reset!
          # Case: restarts after a stop
          with_db(&.exec("DELETE FROM background_jobs"))
          manager = new_manager(Config::JobsConfig.new(enabled: true))
          manager.start
          manager.stop
          manager.worker.should be_nil

          manager.start
          manager.worker.not_nil!.running?.should be_true
        end
      end

      describe "#register_handler", tags: ["db", "redis"] do
        it "fills the dispatch table before start and rejects late registration" do
          # fills the dispatch table before start and the started worker carries it
          with_db(&.exec("DELETE FROM background_jobs"))
          manager = new_manager(Config::JobsConfig.new(enabled: true, poll_interval_s: 60.0))
          manager.handler_for("probe").should be_nil

          manager.register_handler("probe", ProbeHandler)
          manager.handler_for("probe").should eq ProbeHandler

          manager.start
          manager.worker.should_not be_nil
          manager.worker.not_nil!.handlers["probe"]?.should eq ProbeHandler
          manager.stop

          # raises when called after start
          worker = Manager.instance.try(&.worker)
          Manager.instance.try(&.stop)
          if worker
            wait_for { worker.loop_fiber.try(&.dead?) == true }
          end
          Manager.reset!
          with_db(&.exec("DELETE FROM background_jobs"))
          manager = new_manager(Config::JobsConfig.new(enabled: true, poll_interval_s: 60.0))
          manager.start

          expect_raises(Exception, "already started") do
            manager.register_handler("probe", ProbeHandler)
          end
        end
      end

      describe "#enqueue in enqueue-only mode", tags: "db" do
        it "lands the row when the manager is disabled (enqueue-only mode)" do
          with_db(&.exec("DELETE FROM background_jobs"))
          manager = new_manager(Config::JobsConfig.new(enabled: false))
          manager.start

          id = manager.enqueue("test", JSON.parse(%({"n": 1})))
          row = with_db { |db| job_row(db, id) }
          row.should_not be_nil
          row.not_nil![:status].should eq "pending"
          row.not_nil![:attempts].should eq 0
        end
      end

      describe "#enqueue with a running worker", tags: ["db", "redis"] do
        it "delegates to the running worker when enabled" do
          with_db(&.exec("DELETE FROM background_jobs"))
          manager = new_manager(Config::JobsConfig.new(enabled: true, poll_interval_s: 0.05))
          manager.start

          # Future `run_after` keeps the row outside the claim window.
          id = manager.enqueue("test", JSON.parse(%({"n": 1})), run_after: Time.utc + 1.hour)
          row = with_db { |db| job_row(db, id) }
          row.should_not be_nil
          row.not_nil![:status].should eq "pending"
          row.not_nil![:attempts].should eq 0
        end
      end
    end
  end
end
