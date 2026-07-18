module HwflServer.RunsSpec (spec) where

import Control.Exception (try)
import Data.Aeson (Value (..), object)
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.UUID (UUID)
import HwflServer.BlobStore (BlobStore, newFsBlobStore)
import HwflServer.Config (Config (..))
import HwflServer.Db
  ( Db,
    TenantId,
    closeDb,
    connectDb,
    defaultTenantId,
    ensureSchema,
  )
import HwflServer.Runs
  ( ApproveRequest (..),
    CreateRunRequest (..),
    RunError (..),
    RunResponse (..),
    approveRun,
    createAndStartRun,
    getRun,
    getRunMeta,
    getRunShow,
    getRunSnapshot,
    getRunSpans,
    resumeRun,
  )
import HwflServer.Workflows
  ( CreateRevisionRequest (..),
    CreateWorkflowRequest (..),
    RevisionResponse (..),
    WorkflowSummary (..),
    createRevision,
    createWorkflow,
  )
import HwflServer.Workspaces
  ( CreateWorkspaceRequest (..),
    WorkspaceDetail (..),
    createWorkspace,
  )
import System.Environment (lookupEnv)
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

jsonTextField :: Text -> Value -> Maybe Text
jsonTextField name = \case
  Object o ->
    case KM.lookup (Key.fromText name) o of
      Just (String t) -> Just t
      _ -> Nothing
  _ -> Nothing

spec :: Spec
spec = describe "sync runs + approve (Postgres)" $ do
  it "runs a pure fixture to completion with mock provider" $
    withDb $ \cfg db store tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-pure" "pure-demo"
      result <-
        createAndStartRun
          cfg
          db
          store
          tenantId
          CreateRunRequest
            { crrWorkflowId = wid,
              crrWorkflowRevisionId = Just rid,
              crrWorkspaceId = wsid,
              crrWorkspaceTipId = Nothing,
              crrInputs = object [],
              crrMode = "run",
              crrProvider = "mock",
              crrSkipCheck = False,
              crrCost = False,
              crrAsync = False,
              crrClientRequestId = Nothing
            }
      case result of
        Left err -> expectationFailure ("start run: " <> show err)
        Right run -> do
          rrStatus run `shouldBe` "completed"
          rrHwflRunId run `shouldSatisfy` (/= Nothing)
          rrSandboxPath run `shouldBe` Nothing
          fetched <- getRun db tenantId (rrId run)
          case fetched of
            Right r -> rrStatus r `shouldBe` "completed"
            Left err -> expectationFailure ("get run: " <> show err)

  it "pauses on confirm, then approve yes completes" $
    withDb $ \cfg db store tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-confirm" "confirm-demo"
      start <-
        createAndStartRun
          cfg
          db
          store
          tenantId
          CreateRunRequest
            { crrWorkflowId = wid,
              crrWorkflowRevisionId = Just rid,
              crrWorkspaceId = wsid,
              crrWorkspaceTipId = Nothing,
              crrInputs = object [],
              crrMode = "run",
              crrProvider = "mock",
              crrSkipCheck = False,
              crrCost = False,
              crrAsync = False,
              crrClientRequestId = Nothing
            }
      case start of
        Left err -> expectationFailure ("start confirm run: " <> show err)
        Right paused -> do
          rrStatus paused `shouldBe` "awaiting_confirm"
          rrConfirmTitle paused `shouldBe` Just "Proceed?"
          rrSandboxPath paused `shouldSatisfy` (/= Nothing)
          approved <-
            approveRun
              cfg
              db
              store
              tenantId
              (rrId paused)
              (ApproveRequest True)
              "bearer:test"
          case approved of
            Left err -> expectationFailure ("approve: " <> show err)
            Right done -> do
              rrStatus done `shouldBe` "completed"
              rrSandboxPath done `shouldBe` Nothing

  it "rejects resume while awaiting confirm" $
    withDb $ \cfg db store tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-confirm" "confirm-resume"
      start <-
        createAndStartRun
          cfg
          db
          store
          tenantId
          CreateRunRequest
            { crrWorkflowId = wid,
              crrWorkflowRevisionId = Just rid,
              crrWorkspaceId = wsid,
              crrWorkspaceTipId = Nothing,
              crrInputs = object [],
              crrMode = "run",
              crrProvider = "mock",
              crrSkipCheck = False,
              crrCost = False,
              crrAsync = False,
              crrClientRequestId = Nothing
            }
      case start of
        Left err -> expectationFailure ("start: " <> show err)
        Right paused -> do
          resumed <- resumeRun cfg db store tenantId (rrId paused)
          case resumed of
            Left (Conflict "awaiting_confirm" _) -> pure ()
            other -> expectationFailure ("expected conflict, got: " <> show other)

  it "cold-inspects meta, spans, redacted snapshot, and show after completion" $
    withDb $ \cfg db store tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-pure" "inspect-demo"
      start <-
        createAndStartRun
          cfg
          db
          store
          tenantId
          CreateRunRequest
            { crrWorkflowId = wid,
              crrWorkflowRevisionId = Just rid,
              crrWorkspaceId = wsid,
              crrWorkspaceTipId = Nothing,
              crrInputs = object [],
              crrMode = "run",
              crrProvider = "mock",
              crrSkipCheck = False,
              crrCost = False,
              crrAsync = False,
              crrClientRequestId = Nothing
            }
      case start of
        Left err -> expectationFailure ("start: " <> show err)
        Right run -> do
          rrStatus run `shouldBe` "completed"
          rrSandboxPath run `shouldBe` Nothing
          meta <- getRunMeta cfg db store tenantId (rrId run)
          case meta of
            Left err -> expectationFailure ("meta: " <> show err)
            Right v -> do
              jsonTextField "status" v `shouldBe` Just "completed"
              jsonTextField "run_id" v `shouldSatisfy` (/= Nothing)
          spans <- getRunSpans cfg db store tenantId (rrId run) Nothing Nothing Nothing
          case spans of
            Left err -> expectationFailure ("spans: " <> show err)
            Right (Array _) -> pure ()
            Right other -> expectationFailure ("spans not array: " <> show other)
          snap <- getRunSnapshot cfg db store tenantId (rrId run)
          case snap of
            Left err -> expectationFailure ("snapshot: " <> show err)
            Right v -> do
              jsonTextField "run_id" v `shouldSatisfy` (/= Nothing)
              jsonTextField "status" v `shouldBe` Just "completed"
          shown <- getRunShow cfg db store tenantId (rrId run) (Just "summary") Nothing
          case shown of
            Left err -> expectationFailure ("show: " <> show err)
            Right text -> do
              T.isInfixOf "status: completed" text `shouldBe` True
              T.isInfixOf "run:" text `shouldBe` True

  it "warm-inspects while awaiting confirm" $
    withDb $ \cfg db store tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-confirm" "inspect-warm"
      start <-
        createAndStartRun
          cfg
          db
          store
          tenantId
          CreateRunRequest
            { crrWorkflowId = wid,
              crrWorkflowRevisionId = Just rid,
              crrWorkspaceId = wsid,
              crrWorkspaceTipId = Nothing,
              crrInputs = object [],
              crrMode = "run",
              crrProvider = "mock",
              crrSkipCheck = False,
              crrCost = False,
              crrAsync = False,
              crrClientRequestId = Nothing
            }
      case start of
        Left err -> expectationFailure ("start: " <> show err)
        Right paused -> do
          rrStatus paused `shouldBe` "awaiting_confirm"
          rrSandboxPath paused `shouldSatisfy` (/= Nothing)
          meta <- getRunMeta cfg db store tenantId (rrId paused)
          case meta of
            Left err -> expectationFailure ("warm meta: " <> show err)
            Right v ->
              jsonTextField "run_id" v `shouldSatisfy` (/= Nothing)

withDb :: (Config -> Db -> BlobStore -> TenantId -> IO ()) -> IO ()
withDb action = do
  mUrl <- lookupEnv "HWFL_SERVER_DATABASE_URL"
  let url =
        T.pack $
          fromMaybe
            "postgres://hwfl:hwfl@localhost:5433/hwfl_server"
            mUrl
  connected <- try @IOError (connectDb url)
  case connected of
    Left _ -> pendingWith "Postgres not reachable; start docker compose"
    Right db -> do
      ensureSchema db "sql/schema.sql"
      tenantId <- defaultTenantId db
      withSystemTempDirectory "hwfl-runs" $ \dir -> do
        store <- newFsBlobStore (dir <> "/blobs")
        let cfg =
              Config
                { cfgDataRoot = dir,
                  cfgDatabaseUrl = url,
                  cfgBindHost = "127.0.0.1",
                  cfgBindPort = 0,
                  cfgAuthToken = "test",
                  cfgFixturesDir = "fixtures",
                  cfgSchemaPath = "sql/schema.sql",
                  cfgLocalImportRoots = ["fixtures"]
                }
        action cfg db store tenantId
      closeDb db

setupWorkflow ::
  Config ->
  Db ->
  BlobStore ->
  TenantId ->
  Text ->
  Text ->
  IO (UUID, UUID, UUID)
setupWorkflow cfg db store tenantId fixtureKey workflowName = do
  createResult <-
    createWorkflow db tenantId (CreateWorkflowRequest workflowName)
  case createResult of
    Left err -> fail ("create workflow: " <> show err)
    Right summary -> do
      revResult <-
        createRevision
          cfg
          db
          store
          tenantId
          (wsId summary)
          CreateRevisionRequest
            { crrSource = "fixture",
              crrFixtureKey = Just fixtureKey,
              crrLocalPath = Nothing,
              crrEntryPath = Nothing
            }
      case revResult of
        Left err -> fail ("create revision: " <> show err)
        Right rev -> do
          wsResult <-
            createWorkspace db tenantId (CreateWorkspaceRequest (Just "ws"))
          case wsResult of
            Left err -> fail ("create workspace: " <> show err)
            Right ws ->
              pure (wsId summary, rresId rev, wdId ws)
