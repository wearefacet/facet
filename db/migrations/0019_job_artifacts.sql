-- SPDX-License-Identifier: BUSL-1.1
-- Copyright (c) 2026 Amplitude Solutions Ltd

-- Durable job-artifact provenance.
--
-- Job artifacts carry no `artifact_owners` row so the generic artifact
-- gateway never serves them. The `job_artifacts` marker keeps that rule
-- independent of `background_jobs` retention: a terminal job row is pruned
-- after `jobs.retention_days`, while the artifact bytes can remain until the
-- artifact prune window. The marker is written with the artifact row by
-- `ImportExport::Artifacts.put` and deleted by FK cascade with the artifact.
--
-- Existing job artifacts are backfilled from the still-retained
-- `background_jobs` rows. Legacy job artifacts whose job row was already
-- pruned cannot be distinguished from standalone uploads by shape alone.

-- UP

CREATE TABLE job_artifacts (
    artifact_id text      PRIMARY KEY REFERENCES artifacts(id) ON DELETE CASCADE,
    created_at  timestamp NOT NULL DEFAULT now()
);

INSERT INTO job_artifacts (artifact_id)
SELECT refs.artifact_id
FROM (
    SELECT payload->>'file_artifact_id' AS artifact_id FROM background_jobs
    UNION SELECT payload->>'manifest_artifact_id' FROM background_jobs
    UNION SELECT payload->>'bundle_artifact_id' FROM background_jobs
    UNION SELECT payload->>'package_artifact_id' FROM background_jobs
    UNION SELECT payload->>'artifact_id' FROM background_jobs
    UNION SELECT result->>'artifact_id' FROM background_jobs
) refs
JOIN artifacts a ON a.id = refs.artifact_id
WHERE refs.artifact_id IS NOT NULL
ON CONFLICT (artifact_id) DO NOTHING;

-- DOWN

DROP TABLE IF EXISTS job_artifacts;
