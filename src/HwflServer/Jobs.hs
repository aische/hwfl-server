-- | Postgres job queue (SKIP LOCKED) for async run work.
module HwflServer.Jobs
  ( JobId (..),
    JobKind (..),
    JobRow (..),
    AsyncEnqueueResponse (..),
    enqueueJob,
    claimNextJob,
    markJobSucceeded,
    markJobFailed,
    jobKindText,
    parseJobKind,
  )
where

import Data.Aeson (ToJSON (..), object, (.=))
import Data.Aeson qualified as Aeson
import Data.Functor.Contravariant ((>$<))
import Data.Int (Int32)
import Data.Text (Text)
import Data.UUID (UUID)
import Data.UUID.V4 (nextRandom)
import Hasql.Decoders qualified as D
import Hasql.Encoders qualified as E
import Hasql.Session qualified as Session
import Hasql.Statement qualified as Statement
import HwflServer.Db (Db, TenantId (..), runSession)

newtype JobId = JobId {unJobId :: UUID}
  deriving stock (Eq, Show)

data JobKind
  = StartRun
  | ResumeRun
  | StepRun
  | ApproveRun
  deriving stock (Eq, Show)

jobKindText :: JobKind -> Text
jobKindText = \case
  StartRun -> "start_run"
  ResumeRun -> "resume_run"
  StepRun -> "step_run"
  ApproveRun -> "approve_run"

parseJobKind :: Text -> Maybe JobKind
parseJobKind = \case
  "start_run" -> Just StartRun
  "resume_run" -> Just ResumeRun
  "step_run" -> Just StepRun
  "approve_run" -> Just ApproveRun
  _ -> Nothing

data JobRow = JobRow
  { jobId :: UUID,
    jobTenantId :: UUID,
    jobKind :: Text,
    jobStatus :: Text,
    jobRunId :: Maybe UUID,
    jobPayload :: Aeson.Value,
    jobAttempts :: Int32,
    jobMaxAttempts :: Int32
  }
  deriving stock (Eq, Show)

data AsyncEnqueueResponse = AsyncEnqueueResponse
  { aerRunId :: UUID,
    aerJobId :: UUID,
    aerStatus :: Text
  }
  deriving stock (Eq, Show)

instance ToJSON AsyncEnqueueResponse where
  toJSON r =
    object
      [ "run_id" .= show r.aerRunId,
        "job_id" .= show r.aerJobId,
        "status" .= r.aerStatus
      ]

enqueueJob ::
  Db ->
  TenantId ->
  JobKind ->
  Maybe UUID ->
  Aeson.Value ->
  IO JobId
enqueueJob db tenant kind mRunId payload = do
  jobUuid <- nextRandom
  _ <-
    runSession db $
      Session.statement
        ( unTenantId tenant,
          jobUuid,
          jobKindText kind,
          mRunId,
          payload
        )
        insertJobStatement
  pure (JobId jobUuid)

claimNextJob :: Db -> Text -> IO (Maybe JobRow)
claimNextJob db workerId =
  runSession db $
    Session.statement workerId claimJobStatement

markJobSucceeded :: Db -> UUID -> IO ()
markJobSucceeded db jobId =
  runSession db $
    Session.statement jobId succeedJobStatement

markJobFailed :: Db -> UUID -> Text -> Bool -> IO ()
markJobFailed db jobId err dead =
  runSession db $
    Session.statement (jobId, err, dead) failJobStatement

insertJobStatement ::
  Statement.Statement (UUID, UUID, Text, Maybe UUID, Aeson.Value) ()
insertJobStatement =
  Statement.preparable
    "INSERT INTO jobs (id, tenant_id, kind, status, run_id, payload) \
    \VALUES ($2, $1, $3, 'pending', $4, $5)"
    ( ((\(a, _, _, _, _) -> a) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, b, _, _, _) -> b) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, _, c, _, _) -> c) >$< E.param (E.nonNullable E.text))
        <> ((\(_, _, _, d, _) -> d) >$< E.param (E.nullable E.uuid))
        <> ((\(_, _, _, _, e) -> e) >$< E.param (E.nonNullable E.jsonb))
    )
    D.noResult

claimJobStatement :: Statement.Statement Text (Maybe JobRow)
claimJobStatement =
  Statement.preparable
    "UPDATE jobs \
    \SET status = 'running', \
    \    locked_by = $1, \
    \    locked_at = now(), \
    \    attempts = attempts + 1, \
    \    updated_at = now() \
    \WHERE id = ( \
    \  SELECT id FROM jobs \
    \  WHERE status = 'pending' AND run_after <= now() \
    \  ORDER BY created_at \
    \  FOR UPDATE SKIP LOCKED \
    \  LIMIT 1 \
    \) \
    \RETURNING id, tenant_id, kind, status, run_id, payload, attempts, max_attempts"
    (E.param (E.nonNullable E.text))
    ( D.rowMaybe $
        JobRow
          <$> D.column (D.nonNullable D.uuid)
          <*> D.column (D.nonNullable D.uuid)
          <*> D.column (D.nonNullable D.text)
          <*> D.column (D.nonNullable D.text)
          <*> D.column (D.nullable D.uuid)
          <*> D.column (D.nonNullable D.jsonb)
          <*> D.column (D.nonNullable D.int4)
          <*> D.column (D.nonNullable D.int4)
    )

succeedJobStatement :: Statement.Statement UUID ()
succeedJobStatement =
  Statement.preparable
    "UPDATE jobs SET \
    \  status = 'succeeded', \
    \  finished_at = now(), \
    \  updated_at = now(), \
    \  locked_by = NULL, \
    \  locked_at = NULL \
    \WHERE id = $1"
    (E.param (E.nonNullable E.uuid))
    D.noResult

failJobStatement :: Statement.Statement (UUID, Text, Bool) ()
failJobStatement =
  Statement.preparable
    "UPDATE jobs SET \
    \  status = CASE WHEN $3 THEN 'dead' ELSE 'pending' END, \
    \  last_error = $2, \
    \  run_after = CASE WHEN $3 THEN run_after ELSE now() + interval '5 seconds' END, \
    \  finished_at = CASE WHEN $3 THEN now() ELSE NULL END, \
    \  updated_at = now(), \
    \  locked_by = NULL, \
    \  locked_at = NULL \
    \WHERE id = $1"
    ( ((\(a, _, _) -> a) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, b, _) -> b) >$< E.param (E.nonNullable E.text))
        <> ((\(_, _, c) -> c) >$< E.param (E.nonNullable E.bool))
    )
    D.noResult
