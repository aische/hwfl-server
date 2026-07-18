-- | Background job worker and idle-sandbox sweeper.
module HwflServer.Worker
  ( startBackgroundLoops,
    processNextJob,
  )
where

import Control.Concurrent (forkIO, threadDelay)
import Control.Exception (SomeException, try)
import Data.Text (Text)
import Data.Text qualified as T
import HwflServer.BlobStore (BlobStore)
import HwflServer.Config (Config (..))
import HwflServer.Db (Db, TenantId (..))
import HwflServer.Hwfl.ObserverBus (ObserverBus)
import HwflServer.Jobs
  ( JobKind (..),
    JobRow (..),
    claimNextJob,
    markJobFailed,
    markJobSucceeded,
    parseJobKind,
  )
import HwflServer.Runs
  ( RunError (..),
    executeQueuedStart,
    tearDownIdleSandboxes,
  )

startBackgroundLoops ::
  Config ->
  Db ->
  BlobStore ->
  ObserverBus ->
  TenantId ->
  IO ()
startBackgroundLoops cfg db store bus tenant = do
  _ <- forkIO (workerLoop cfg db store bus tenant)
  _ <- forkIO (idleSweepLoop cfg db store tenant)
  pure ()

workerLoop ::
  Config ->
  Db ->
  BlobStore ->
  ObserverBus ->
  TenantId ->
  IO ()
workerLoop cfg db store bus tenant = do
  _ <- processNextJob cfg db store bus tenant
  threadDelay (500 * 1000)
  workerLoop cfg db store bus tenant

idleSweepLoop :: Config -> Db -> BlobStore -> TenantId -> IO ()
idleSweepLoop cfg db store tenant = do
  _ <- try @SomeException (tearDownIdleSandboxes cfg db store tenant)
  -- Sweep about once per minute (or sooner when TTL is tiny in tests via direct call).
  threadDelay (60 * 1000 * 1000)
  idleSweepLoop cfg db store tenant

-- | Claim and process at most one pending job. Returns True if a job ran.
processNextJob ::
  Config ->
  Db ->
  BlobStore ->
  ObserverBus ->
  TenantId ->
  IO Bool
processNextJob cfg db store bus tenant = do
  mJob <- claimNextJob db cfg.cfgWorkerId
  case mJob of
    Nothing -> pure False
    Just job -> do
      result <- try @SomeException (runJob cfg db store bus tenant job)
      case result of
        Left ex -> do
          let dead = job.jobAttempts >= job.jobMaxAttempts
          markJobFailed db job.jobId (T.pack (show ex)) dead
          pure True
        Right (Left err) -> do
          let dead = job.jobAttempts >= job.jobMaxAttempts
          markJobFailed db job.jobId (renderRunError err) dead
          pure True
        Right (Right ()) -> do
          markJobSucceeded db job.jobId
          pure True

runJob ::
  Config ->
  Db ->
  BlobStore ->
  ObserverBus ->
  TenantId ->
  JobRow ->
  IO (Either RunError ())
runJob cfg db store bus tenant job =
  case parseJobKind job.jobKind of
    Just StartRun ->
      case job.jobRunId of
        Nothing ->
          pure $
            Left (DriverFailed "run_failed" "start_run job missing run_id")
        Just runId -> do
          -- Job tenant may differ from default in future; v1 uses env tenant.
          let jobTenant =
                if job.jobTenantId == unTenantId tenant
                  then tenant
                  else TenantId job.jobTenantId
          result <- executeQueuedStart cfg db store bus jobTenant runId
          pure $ case result of
            Left err -> Left err
            Right _ -> Right ()
    Just ResumeRun ->
      pure $
        Left (DriverFailed "run_failed" "resume_run jobs not wired yet; use HTTP resume")
    Just StepRun ->
      pure $
        Left (DriverFailed "run_failed" "step_run jobs not wired yet")
    Just ApproveRun ->
      pure $
        Left (DriverFailed "run_failed" "approve_run jobs not wired yet; use HTTP approve")
    Nothing ->
      pure $
        Left (DriverFailed "run_failed" ("unknown job kind: " <> job.jobKind))

renderRunError :: RunError -> Text
renderRunError = \case
  RunNotFound -> "run not found"
  WorkflowNotFound -> "workflow not found"
  RevisionNotFound -> "revision not found"
  WorkspaceNotFound -> "workspace not found"
  TipNotFound -> "tip not found"
  ArtifactsNotFound -> "artifacts not found"
  ValidationError code msg -> code <> ": " <> msg
  Conflict code msg -> code <> ": " <> msg
  CheckFailed msg -> "check_failed: " <> msg
  DriverFailed code msg -> code <> ": " <> msg
