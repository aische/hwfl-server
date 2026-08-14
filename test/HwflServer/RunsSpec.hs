module HwflServer.RunsSpec (spec) where

import Control.Concurrent.STM (TChan, atomically, tryReadTChan)
import Data.Aeson (Value (..), object)
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.Text (Text)
import Data.Text qualified as T
import Data.UUID (UUID)
import HwflServer.BlobStore (BlobStore, newFsBlobStore)
import HwflServer.Config (Config (..))
import HwflServer.Db
  ( Db,
    TenantId (..),
  )
import HwflServer.Hwfl.ObserverBus
  ( LiveEvent (..),
    ObserverBus,
    newObserverBus,
    subscribe,
  )
import HwflServer.Jobs (AsyncEnqueueResponse (..))
import HwflServer.Runs
  ( ApproveRequest (..),
    ChooseRequest (..),
    CreateRunRequest (..),
    CreateRunResult (..),
    ExtendRequest (..),
    ReplyRequest (..),
    RunError (..),
    RunResponse (..),
    approveRun,
    chooseRun,
    createAndStartRun,
    extendRun,
    getRun,
    getRunMeta,
    getRunShow,
    getRunSnapshot,
    getRunSpans,
    getRunWorkspaceArchive,
    replyRun,
    resumeRun,
    stepRun,
    tearDownIdleSandboxes,
  )
import HwflServer.Worker (processNextJob)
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
    TipFileEntry (..),
    TipFilesResponse (..),
    TipResponse (..),
    WorkspaceDetail (..),
    createTipFromArchive,
    createWorkspace,
    downloadCurrentTip,
    getWorkspace,
    listTipFiles,
    readTipFile,
  )
import HwflServer.Sandbox (ArchiveEntry (..), listArchiveEntries, packDirectory)
import HwflServer.TestDb (withTestDb)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec
import Data.ByteString qualified as BS

jsonTextField :: Text -> Value -> Maybe Text
jsonTextField name = \case
  Object o ->
    case KM.lookup (Key.fromText name) o of
      Just (String t) -> Just t
      _ -> Nothing
  _ -> Nothing

expectSync :: Either RunError CreateRunResult -> IO RunResponse
expectSync = \case
  Left err -> expectationFailure ("start run: " <> show err) >> fail "unreachable"
  Right (CreateRunSync r) -> pure r
  Right (CreateRunAsync a) ->
    expectationFailure ("expected sync run, got async: " <> show a) >> fail "unreachable"

spec :: Spec
spec = describe "runs (Postgres)" $ do
  it "archives workspace tip before tear-down after fs.write run" $
    withDb $ \cfg db store bus tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-write" "write-demo"
      run <-
        expectSync
          =<< createAndStartRun
            cfg
            db
            store
            bus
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
      rrStatus run `shouldBe` "completed"
      rrSandboxPath run `shouldBe` Nothing
      let sandboxRoot =
            cfg.cfgDataRoot
              </> "sandboxes"
              </> show (unTenantId tenantId)
              </> show (rrId run)
      doesDirectoryExist sandboxRoot `shouldReturn` False
      detail <- getWorkspace db tenantId wsid
      tipId <- case detail of
        Left err -> expectationFailure ("workspace: " <> show err) >> fail "unreachable"
        Right d -> case wdCurrentTipId d of
          Nothing -> expectationFailure "expected current tip after write run" >> fail "unreachable"
          Just tid -> pure tid
      listed <- listTipFiles db store tenantId wsid tipId
      case listed of
        Left err -> expectationFailure ("tip files: " <> show err)
        Right TipFilesResponse {tfrFiles} -> do
          let paths = map tfePath tfrFiles
          paths `shouldContain` ["agent-out.txt"]
          any (T.isPrefixOf ".hwfl") paths `shouldBe` False
      contents <- readTipFile db store tenantId wsid tipId ["agent-out.txt"]
      case contents of
        Right bytes -> bytes `shouldBe` "coding-agent output"
        Left err -> expectationFailure ("read tip file: " <> show err)
      downloaded <- downloadCurrentTip db store tenantId wsid
      case downloaded of
        Left err -> expectationFailure ("download: " <> show err)
        Right archive -> case listArchiveEntries archive of
          Left err -> expectationFailure ("list archive: " <> show err)
          Right entries -> do
            map aePath entries `shouldContain` ["agent-out.txt"]
            any (T.isPrefixOf ".hwfl" . T.pack . aePath) entries
              `shouldBe` False
      cold <- getRunWorkspaceArchive db tenantId (rrId run)
      case cold of
        Left (Conflict "sandbox_not_warm" _) -> pure ()
        other -> expectationFailure ("expected sandbox_not_warm, got: " <> show other)

  it "downloads live warm workspace without promoting a tip" $
    withDb $ \cfg db store bus tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-write-ask" "write-ask-demo"
      paused <-
        expectSync
          =<< createAndStartRun
            cfg
            db
            store
            bus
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
      rrStatus paused `shouldBe` "awaiting_input"
      rrSandboxPath paused `shouldSatisfy` (/= Nothing)
      wsBefore <- getWorkspace db tenantId wsid
      case wsBefore of
        Left err -> expectationFailure ("workspace: " <> show err)
        Right d -> wdCurrentTipId d `shouldBe` Nothing
      live <- getRunWorkspaceArchive db tenantId (rrId paused)
      case live of
        Left err -> expectationFailure ("live workspace: " <> show err)
        Right archive -> case listArchiveEntries archive of
          Left err -> expectationFailure ("list archive: " <> show err)
          Right entries -> do
            map aePath entries `shouldContain` ["agent-out.txt"]
            any (T.isPrefixOf ".hwfl" . T.pack . aePath) entries
              `shouldBe` False
      wsAfter <- getWorkspace db tenantId wsid
      case wsAfter of
        Left err -> expectationFailure ("workspace after download: " <> show err)
        Right d -> wdCurrentTipId d `shouldBe` Nothing
      replied <-
        replyRun
          cfg
          db
          store
          bus
          tenantId
          (rrId paused)
          (ReplyRequest "/quit")
      case replied of
        Left err -> expectationFailure ("reply: " <> show err)
        Right done -> rrStatus done `shouldBe` "completed"

  it "result tip parents the start tip and preserves tip files" $
    withDb $ \cfg db store bus tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-step" "tip-chain"
      let tipDir = cfg.cfgDataRoot </> "tip-chain"
      createDirectoryIfMissing True tipDir
      BS.writeFile (tipDir </> "a.txt") "A"
      BS.writeFile (tipDir </> "b.txt") "B"
      BS.writeFile (tipDir </> "c.txt") "C"
      archive <- packDirectory tipDir
      tipResult <- createTipFromArchive db store tenantId wsid archive
      startTipId <- case tipResult of
        Left err -> fail ("create tip: " <> show err)
        Right tip -> pure (tresId tip)
      paused <-
        expectSync
          =<< createAndStartRun
            cfg
            db
            store
            bus
            tenantId
            CreateRunRequest
              { crrWorkflowId = wid,
                crrWorkflowRevisionId = Just rid,
                crrWorkspaceId = wsid,
                crrWorkspaceTipId = Just startTipId,
                crrInputs = object [],
                crrMode = "step",
                crrProvider = "mock",
                crrSkipCheck = False,
                crrCost = False,
                crrAsync = False,
                crrClientRequestId = Nothing
              }
      final <- case rrStatus paused of
        "completed" -> pure paused
        "paused" -> stepUntilDone cfg db store bus tenantId (rrId paused) 20
        other ->
          expectationFailure ("expected paused or completed, got: " <> T.unpack other)
            >> fail "unreachable"
      rrStatus final `shouldBe` "completed"
      rrSandboxPath final `shouldBe` Nothing
      detail <- getWorkspace db tenantId wsid
      case detail of
        Left err -> expectationFailure (show err)
        Right d -> do
          wdCurrentTipId d `shouldSatisfy` (/= Just startTipId)
          case wdCurrentTip d of
            Nothing -> expectationFailure "missing result tip"
            Just tip -> do
              tresParentTipId tip `shouldBe` Just startTipId
              listed <- listTipFiles db store tenantId wsid (tresId tip)
              case listed of
                Left err -> expectationFailure (show err)
                Right TipFilesResponse {tfrFiles} -> do
                  let paths = map tfePath tfrFiles
                  paths `shouldContain` ["a.txt"]
                  paths `shouldContain` ["b.txt"]
                  paths `shouldContain` ["c.txt"]
                  any (T.isPrefixOf ".hwfl") paths `shouldBe` False

  it "runs a pure fixture to completion with mock provider" $
    withDb $ \cfg db store bus tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-pure" "pure-demo"
      run <-
        expectSync
          =<< createAndStartRun
            cfg
            db
            store
            bus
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
      rrStatus run `shouldBe` "completed"
      rrHwflRunId run `shouldSatisfy` (/= Nothing)
      rrSandboxPath run `shouldBe` Nothing
      fetched <- getRun db tenantId (rrId run)
      case fetched of
        Right r -> rrStatus r `shouldBe` "completed"
        Left err -> expectationFailure ("get run: " <> show err)

  it "pauses on confirm, then approve yes completes" $
    withDb $ \cfg db store bus tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-confirm" "confirm-demo"
      paused <-
        expectSync
          =<< createAndStartRun
            cfg
            db
            store
            bus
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
      rrStatus paused `shouldBe` "awaiting_confirm"
      rrConfirmTitle paused `shouldBe` Just "Proceed?"
      rrSandboxPath paused `shouldSatisfy` (/= Nothing)
      approved <-
        approveRun
          cfg
          db
          store
          bus
          tenantId
          (rrId paused)
          (ApproveRequest True)
          "bearer:test"
      case approved of
        Left err -> expectationFailure ("approve: " <> show err)
        Right done -> do
          rrStatus done `shouldBe` "completed"
          rrSandboxPath done `shouldBe` Nothing

  it "pauses on choice, then choose completes" $
    withDb $ \cfg db store bus tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-choose" "choose-demo"
      paused <-
        expectSync
          =<< createAndStartRun
            cfg
            db
            store
            bus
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
      rrStatus paused `shouldBe` "awaiting_choice"
      rrConfirmTitle paused `shouldBe` Just "Deploy target?"
      rrChoiceOptions paused `shouldBe` Just ["staging", "prod", "abort"]
      rrSandboxPath paused `shouldSatisfy` (/= Nothing)
      chosen <-
        chooseRun
          cfg
          db
          store
          bus
          tenantId
          (rrId paused)
          (ChooseRequest "staging")
      case chosen of
        Left err -> expectationFailure ("choose: " <> show err)
        Right done -> do
          rrStatus done `shouldBe` "completed"
          rrSandboxPath done `shouldBe` Nothing
          rrChoiceOptions done `shouldBe` Nothing

  it "rejects invalid choice selection without changing status" $
    withDb $ \cfg db store bus tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-choose" "choose-invalid"
      paused <-
        expectSync
          =<< createAndStartRun
            cfg
            db
            store
            bus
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
      bad <-
        chooseRun
          cfg
          db
          store
          bus
          tenantId
          (rrId paused)
          (ChooseRequest "nope")
      case bad of
        Left (ValidationError "invalid_choice" _) -> pure ()
        other -> expectationFailure ("expected invalid_choice, got: " <> show other)
      still <- getRun db tenantId (rrId paused)
      case still of
        Right r -> rrStatus r `shouldBe` "awaiting_choice"
        Left err -> expectationFailure ("get run: " <> show err)

  it "rejects choose while awaiting confirm" $
    withDb $ \cfg db store bus tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-confirm" "choose-wrong-status"
      paused <-
        expectSync
          =<< createAndStartRun
            cfg
            db
            store
            bus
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
      chosen <-
        chooseRun
          cfg
          db
          store
          bus
          tenantId
          (rrId paused)
          (ChooseRequest "staging")
      case chosen of
        Left (Conflict "conflict" _) -> pure ()
        other -> expectationFailure ("expected conflict, got: " <> show other)

  it "pauses on ask, then reply /quit completes" $
    withDb $ \cfg db store bus tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-chat" "chat-demo"
      paused <-
        expectSync
          =<< createAndStartRun
            cfg
            db
            store
            bus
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
      rrStatus paused `shouldBe` "awaiting_input"
      rrConfirmTitle paused `shouldBe` Just "You>"
      rrSandboxPath paused `shouldSatisfy` (/= Nothing)
      replied <-
        replyRun
          cfg
          db
          store
          bus
          tenantId
          (rrId paused)
          (ReplyRequest "/quit")
      case replied of
        Left err -> expectationFailure ("reply: " <> show err)
        Right done -> do
          rrStatus done `shouldBe` "completed"
          rrSandboxPath done `shouldBe` Nothing

  it "rejects resume while awaiting choice" $
    withDb $ \cfg db store bus tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-choose" "choose-resume"
      paused <-
        expectSync
          =<< createAndStartRun
            cfg
            db
            store
            bus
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
      resumed <- resumeRun cfg db store bus tenantId (rrId paused)
      case resumed of
        Left (Conflict "awaiting_choice" msg) ->
          T.isInfixOf "call choose" msg `shouldBe` True
        other -> expectationFailure ("expected conflict, got: " <> show other)

  it "pauses on agent max_rounds, then extend completes" $
    withDb $ \cfg db store bus tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-extend" "extend-demo"
      paused <-
        expectSync
          =<< createAndStartRun
            cfg
            db
            store
            bus
            tenantId
            CreateRunRequest
              { crrWorkflowId = wid,
                crrWorkflowRevisionId = Just rid,
                crrWorkspaceId = wsid,
                crrWorkspaceTipId = Nothing,
                crrInputs = object [],
                crrMode = "run",
                crrProvider = "mock-agent",
                crrSkipCheck = False,
                crrCost = False,
                crrAsync = False,
                crrClientRequestId = Nothing
              }
      rrStatus paused `shouldBe` "awaiting_extend"
      rrConfirmTitle paused `shouldBe` Just "agent exhausted 1 rounds"
      rrSandboxPath paused `shouldSatisfy` (/= Nothing)
      case rrOutcomeSummary paused of
        Just (Object o) -> do
          KM.lookup (Key.fromText "rounds_used") o `shouldBe` Just (Number 1)
          KM.lookup (Key.fromText "rounds_budget") o `shouldBe` Just (Number 1)
          KM.lookup (Key.fromText "suggested_extra") o `shouldBe` Just (Number 1)
        other -> expectationFailure ("expected extend summary, got: " <> show other)
      extended <-
        extendRun
          cfg
          db
          store
          bus
          tenantId
          (rrId paused)
          (ExtendRequest 4)
      case extended of
        Left err -> expectationFailure ("extend: " <> show err)
        Right done -> do
          rrStatus done `shouldBe` "completed"
          rrSandboxPath done `shouldBe` Nothing

  it "rejects extra_rounds <= 0 without changing status" $
    withDb $ \cfg db store bus tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-extend" "extend-invalid"
      paused <-
        expectSync
          =<< createAndStartRun
            cfg
            db
            store
            bus
            tenantId
            CreateRunRequest
              { crrWorkflowId = wid,
                crrWorkflowRevisionId = Just rid,
                crrWorkspaceId = wsid,
                crrWorkspaceTipId = Nothing,
                crrInputs = object [],
                crrMode = "run",
                crrProvider = "mock-agent",
                crrSkipCheck = False,
                crrCost = False,
                crrAsync = False,
                crrClientRequestId = Nothing
              }
      bad <-
        extendRun
          cfg
          db
          store
          bus
          tenantId
          (rrId paused)
          (ExtendRequest 0)
      case bad of
        Left (ValidationError "invalid_extend" _) -> pure ()
        other -> expectationFailure ("expected invalid_extend, got: " <> show other)
      still <- getRun db tenantId (rrId paused)
      case still of
        Right r -> rrStatus r `shouldBe` "awaiting_extend"
        Left err -> expectationFailure ("get run: " <> show err)

  it "rejects resume while awaiting extend" $
    withDb $ \cfg db store bus tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-extend" "extend-resume"
      paused <-
        expectSync
          =<< createAndStartRun
            cfg
            db
            store
            bus
            tenantId
            CreateRunRequest
              { crrWorkflowId = wid,
                crrWorkflowRevisionId = Just rid,
                crrWorkspaceId = wsid,
                crrWorkspaceTipId = Nothing,
                crrInputs = object [],
                crrMode = "run",
                crrProvider = "mock-agent",
                crrSkipCheck = False,
                crrCost = False,
                crrAsync = False,
                crrClientRequestId = Nothing
              }
      resumed <- resumeRun cfg db store bus tenantId (rrId paused)
      case resumed of
        Left (Conflict "awaiting_extend" msg) ->
          T.isInfixOf "call extend" msg `shouldBe` True
        other -> expectationFailure ("expected conflict, got: " <> show other)

  it "rejects resume while awaiting confirm" $
    withDb $ \cfg db store bus tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-confirm" "confirm-resume"
      paused <-
        expectSync
          =<< createAndStartRun
            cfg
            db
            store
            bus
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
      resumed <- resumeRun cfg db store bus tenantId (rrId paused)
      case resumed of
        Left (Conflict "awaiting_confirm" _) -> pure ()
        other -> expectationFailure ("expected conflict, got: " <> show other)

  it "steps a paused StepOnce run to completion" $
    withDb $ \cfg db store bus tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-step" "step-demo"
      let tipDir = cfg.cfgDataRoot </> "tip-step"
      createDirectoryIfMissing True tipDir
      BS.writeFile (tipDir </> "a.txt") "A"
      BS.writeFile (tipDir </> "b.txt") "B"
      BS.writeFile (tipDir </> "c.txt") "C"
      archive <- packDirectory tipDir
      tipResult <- createTipFromArchive db store tenantId wsid archive
      tipId <- case tipResult of
        Left err -> fail ("create tip: " <> show err)
        Right tip -> pure (tresId tip)
      paused <-
        expectSync
          =<< createAndStartRun
            cfg
            db
            store
            bus
            tenantId
            CreateRunRequest
              { crrWorkflowId = wid,
                crrWorkflowRevisionId = Just rid,
                crrWorkspaceId = wsid,
                crrWorkspaceTipId = Just tipId,
                crrInputs = object [],
                crrMode = "step",
                crrProvider = "mock",
                crrSkipCheck = False,
                crrCost = False,
                crrAsync = False,
                crrClientRequestId = Nothing
              }
      case rrStatus paused of
        "completed" -> pure () -- tiny machines may finish in one StepOnce
        "paused" -> do
          final <- stepUntilDone cfg db store bus tenantId (rrId paused) 20
          rrStatus final `shouldBe` "completed"
        other ->
          expectationFailure ("expected paused or completed, got: " <> T.unpack other)

  it "rejects step while awaiting confirm" $
    withDb $ \cfg db store bus tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-confirm" "confirm-step"
      paused <-
        expectSync
          =<< createAndStartRun
            cfg
            db
            store
            bus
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
      stepped <- stepRun cfg db store bus tenantId (rrId paused)
      case stepped of
        Left (Conflict "awaiting_confirm" _) -> pure ()
        other -> expectationFailure ("expected conflict, got: " <> show other)

  it "cold-inspects meta, spans, redacted snapshot, and show after completion" $
    withDb $ \cfg db store bus tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-pure" "inspect-demo"
      run <-
        expectSync
          =<< createAndStartRun
            cfg
            db
            store
            bus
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
    withDb $ \cfg db store bus tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-confirm" "inspect-warm"
      paused <-
        expectSync
          =<< createAndStartRun
            cfg
            db
            store
            bus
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
      rrStatus paused `shouldBe` "awaiting_confirm"
      rrSandboxPath paused `shouldSatisfy` (/= Nothing)
      meta <- getRunMeta cfg db store tenantId (rrId paused)
      case meta of
        Left err -> expectationFailure ("warm meta: " <> show err)
        Right v ->
          jsonTextField "run_id" v `shouldSatisfy` (/= Nothing)

  it "publishes paused Observer events on the bus" $
    withDb $ \cfg db store bus tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-confirm" "obs-bus"
      asyncResult <-
        createAndStartRun
          cfg
          db
          store
          bus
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
              crrAsync = True,
              crrClientRequestId = Nothing
            }
      case asyncResult of
        Left err -> expectationFailure ("async enqueue: " <> show err)
        Right (CreateRunSync _) -> expectationFailure "expected async enqueue"
        Right (CreateRunAsync enq) -> do
          ch <- subscribe bus enq.aerRunId
          _ <- processNextJob cfg db store bus tenantId
          evs <- drainEvents ch 32
          any (\e -> e.leType == "paused") evs `shouldBe` True

  it "async start_run job completes via worker" $
    withDb $ \cfg db store bus tenantId -> do
      (wid, rid, wsid) <- setupWorkflow cfg db store tenantId "run-pure" "async-demo"
      enqueued <-
        createAndStartRun
          cfg
          db
          store
          bus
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
              crrAsync = True,
              crrClientRequestId = Nothing
            }
      case enqueued of
        Left err -> expectationFailure ("enqueue: " <> show err)
        Right (CreateRunSync _) -> expectationFailure "expected async"
        Right (CreateRunAsync enq) -> do
          aerStatus enq `shouldBe` "queued"
          queued <- getRun db tenantId enq.aerRunId
          case queued of
            Right r -> rrStatus r `shouldBe` "queued"
            Left err -> expectationFailure ("get queued: " <> show err)
          processed <- processNextJob cfg db store bus tenantId
          processed `shouldBe` True
          done <- getRun db tenantId enq.aerRunId
          case done of
            Right r -> rrStatus r `shouldBe` "completed"
            Left err -> expectationFailure ("get done: " <> show err)

  it "idle TTL tears down sandbox; approve rehydrates and completes" $
    withDb $ \cfg db store bus tenantId -> do
      let cfg' = cfg {cfgSandboxIdleTtlSec = 0}
      (wid, rid, wsid) <- setupWorkflow cfg' db store tenantId "run-confirm" "ttl-demo"
      paused <-
        expectSync
          =<< createAndStartRun
            cfg'
            db
            store
            bus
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
      rrStatus paused `shouldBe` "awaiting_confirm"
      case rrSandboxPath paused of
        Nothing -> expectationFailure "expected warm sandbox"
        Just path -> do
          existsBefore <- doesDirectoryExist (T.unpack path)
          existsBefore `shouldBe` True
          n <- tearDownIdleSandboxes cfg' db store tenantId
          n `shouldSatisfy` (>= 1)
          existsAfter <- doesDirectoryExist (T.unpack path)
          existsAfter `shouldBe` False
          cold <- getRun db tenantId (rrId paused)
          case cold of
            Right r -> rrSandboxPath r `shouldBe` Nothing
            Left err -> expectationFailure ("get cold: " <> show err)
          approved <-
            approveRun
              cfg'
              db
              store
              bus
              tenantId
              (rrId paused)
              (ApproveRequest True)
              "bearer:test"
          case approved of
            Left err -> expectationFailure ("approve after TTL: " <> show err)
            Right done -> rrStatus done `shouldBe` "completed"

withDb ::
  (Config -> Db -> BlobStore -> ObserverBus -> TenantId -> IO ()) ->
  IO ()
withDb action =
  withTestDb $ \url db tenantId ->
    withSystemTempDirectory "hwfl-runs" $ \dir -> do
      store <- newFsBlobStore (dir <> "/blobs")
      bus <- newObserverBus
      let cfg =
            Config
              { cfgDataRoot = dir,
                cfgDatabaseUrl = url,
                cfgBindHost = "127.0.0.1",
                cfgBindPort = 0,
                cfgAuthToken = "test",
                cfgFixturesDir = "fixtures",
                cfgSchemaPath = "sql/schema.sql",
                cfgLocalImportRoots = ["fixtures"],
                cfgSandboxIdleTtlSec = 300,
                cfgSseHeartbeatSec = 15,
                cfgWorkerId = "test-worker",
                cfgModelCatalog = "model-catalog.json",
                cfgLlmDump = False
              }
      action cfg db store bus tenantId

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

stepUntilDone ::
  Config ->
  Db ->
  BlobStore ->
  ObserverBus ->
  TenantId ->
  UUID ->
  Int ->
  IO RunResponse
stepUntilDone _ _ _ _ _ _ 0 =
  fail "stepUntilDone: exceeded max steps"
stepUntilDone cfg db store bus tenantId runId n = do
  result <- stepRun cfg db store bus tenantId runId
  case result of
    Left err -> fail ("step: " <> show err)
    Right r ->
      case r.rrStatus of
        "completed" -> pure r
        "paused" -> stepUntilDone cfg db store bus tenantId runId (n - 1)
        other -> fail ("stepUntilDone: unexpected status " <> T.unpack other)

drainEvents :: TChan LiveEvent -> Int -> IO [LiveEvent]
drainEvents _ 0 = pure []
drainEvents chan n = do
  mEv <- atomically (tryReadTChan chan)
  case mEv of
    Nothing -> pure []
    Just ev -> fmap (ev :) (drainEvents chan (n - 1))
