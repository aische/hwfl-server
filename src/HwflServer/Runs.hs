-- | Run persistence and sync/async driver orchestration (Phase 2).
module HwflServer.Runs
  ( RunId (..),
    CreateRunRequest (..),
    ApproveRequest (..),
    ChooseRequest (..),
    ReplyRequest (..),
    ExtendRequest (..),
    RunResponse (..),
    RunError (..),
    CreateRunResult (..),
    createAndStartRun,
    listRuns,
    getRun,
    resumeRun,
    stepRun,
    approveRun,
    chooseRun,
    replyRun,
    extendRun,
    getRunMeta,
    getRunSpans,
    getRunSnapshot,
    getRunShow,
    getRunWorkspaceArchive,
    executeQueuedStart,
    tearDownIdleSandboxes,
  )
where

import Control.Exception (SomeException, bracket, try)
import Control.Monad (when)
import Data.Aeson (FromJSON (..), Result (..), ToJSON (..), object, withObject, (.:), (.:?), (.=))
import Data.Aeson qualified as Aeson
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString qualified as BS
import Data.Functor.Contravariant ((>$<))
import Data.Int (Int32)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (Day (..), UTCTime (..))
import Data.UUID (UUID, nil)
import Data.UUID.V4 (nextRandom)
import Hasql.Decoders qualified as D
import Hasql.Encoders qualified as E
import Hasql.Session qualified as Session
import Hasql.Statement qualified as Statement
import Hwfl.Ast.Name (Ident)
import Hwfl.Driver
  ( DriverError (..),
    RunOutcome,
    SpanFilter (..),
    renderDriverError,
  )
import Hwfl.Eval.Value (Value)
import Hwfl.Llm.Provider (LlmProvider)
import Hwfl.Obs.Observer (Observer)
import Hwfl.Runtime.Eval (StepMode (..))
import HwflServer.BlobStore (BlobId (..), BlobStore (..))
import HwflServer.Config (Config (..))
import HwflServer.Db (Db, TenantId (..), runSession)
import HwflServer.Hwfl.Bridge
  ( approveDriver,
    chooseDriver,
    inputsFromJson,
    outcomeError,
    outcomeHwflRunId,
    outcomePauseFields,
    outcomeStatus,
    outcomeSummary,
    parseShowMode,
    readMetaJson,
    readRedactedSnapshotJson,
    readSpansJson,
    replyDriver,
    extendDriver,
    resolveModelCatalog,
    resolveProvider,
    resumeDriver,
    runDriver,
    showDriver,
    stepDriver,
    validateProviderName,
  )
import HwflServer.Hwfl.ObserverBus (ObserverBus, busObserver)
import HwflServer.Jobs
  ( AsyncEnqueueResponse (..),
    JobId (..),
    JobKind (StartRun),
    enqueueJob,
  )
import HwflServer.Sandbox
  ( WarmSandbox (..),
    ensureWarmRunSandbox,
    packWorkspaceTipArchive,
    restoreRunStoreArtifacts,
    tearDownSandbox,
  )
import HwflServer.Workspaces (TipResponse (..), createTipFromArchiveWithParent)
import System.Directory
  ( createDirectoryIfMissing,
    doesDirectoryExist,
    doesFileExist,
    removePathForcibly,
  )
import System.FilePath ((</>))

newtype RunId = RunId {unRunId :: UUID}
  deriving stock (Eq, Show)

data CreateRunRequest = CreateRunRequest
  { crrWorkflowId :: UUID,
    crrWorkflowRevisionId :: Maybe UUID,
    crrWorkspaceId :: UUID,
    crrWorkspaceTipId :: Maybe UUID,
    crrInputs :: Aeson.Value,
    crrMode :: Text,
    crrProvider :: Text,
    crrSkipCheck :: Bool,
    crrCost :: Bool,
    crrAsync :: Bool,
    crrClientRequestId :: Maybe Text
  }
  deriving stock (Eq, Show)

instance FromJSON CreateRunRequest where
  parseJSON = withObject "CreateRunRequest" $ \o -> do
    workflowId <- o .: "workflow_id"
    revisionId <- o .:? "workflow_revision_id"
    workspaceId <- o .: "workspace_id"
    tipId <- o .:? "workspace_tip_id"
    inputs <- fromMaybe (object []) <$> o .:? "inputs"
    mode <- fromMaybe ("run" :: Text) <$> o .:? "mode"
    provider <- fromMaybe ("mock" :: Text) <$> o .:? "provider"
    skipCheck <- fromMaybe False <$> o .:? "skip_check"
    cost <- fromMaybe False <$> o .:? "cost"
    mAsync <- o .:? "async"
    let asyncFlag = fromMaybe (provider /= "mock") mAsync
    clientReq <- o .:? "client_request_id"
    pure
      CreateRunRequest
        { crrWorkflowId = workflowId,
          crrWorkflowRevisionId = revisionId,
          crrWorkspaceId = workspaceId,
          crrWorkspaceTipId = tipId,
          crrInputs = inputs,
          crrMode = mode,
          crrProvider = provider,
          crrSkipCheck = skipCheck,
          crrCost = cost,
          crrAsync = asyncFlag,
          crrClientRequestId = clientReq
        }

newtype ApproveRequest = ApproveRequest
  { arYes :: Bool
  }
  deriving stock (Eq, Show)

instance FromJSON ApproveRequest where
  parseJSON = withObject "ApproveRequest" $ \o ->
    ApproveRequest <$> o .: "yes"

newtype ChooseRequest = ChooseRequest
  { crSelected :: Text
  }
  deriving stock (Eq, Show)

instance FromJSON ChooseRequest where
  parseJSON = withObject "ChooseRequest" $ \o ->
    ChooseRequest <$> o .: "selected"

newtype ReplyRequest = ReplyRequest
  { rrText :: Text
  }
  deriving stock (Eq, Show)

instance FromJSON ReplyRequest where
  parseJSON = withObject "ReplyRequest" $ \o ->
    ReplyRequest <$> o .: "text"

newtype ExtendRequest = ExtendRequest
  { erExtraRounds :: Int
  }
  deriving stock (Eq, Show)

instance FromJSON ExtendRequest where
  parseJSON = withObject "ExtendRequest" $ \o ->
    ExtendRequest <$> o .: "extra_rounds"

data RunResponse = RunResponse
  { rrId :: UUID,
    rrWorkflowId :: UUID,
    rrWorkflowRevisionId :: UUID,
    rrWorkspaceId :: UUID,
    rrWorkspaceTipId :: Maybe UUID,
    rrHwflRunId :: Maybe Text,
    rrStatus :: Text,
    rrInputs :: Aeson.Value,
    rrProviderName :: Text,
    rrMode :: Text,
    rrSkipCheck :: Bool,
    rrCostEnabled :: Bool,
    rrClientRequestId :: Maybe Text,
    rrErrorCode :: Maybe Text,
    rrErrorMessage :: Maybe Text,
    rrConfirmTitle :: Maybe Text,
    rrConfirmDetail :: Maybe Text,
    rrChoiceOptions :: Maybe [Text],
    rrOutcomeSummary :: Maybe Aeson.Value,
    rrSandboxPath :: Maybe Text,
    rrStartedAt :: Maybe UTCTime,
    rrFinishedAt :: Maybe UTCTime,
    rrCreatedAt :: UTCTime,
    rrUpdatedAt :: UTCTime
  }
  deriving stock (Eq, Show)

instance ToJSON RunResponse where
  toJSON r =
    object
      [ "id" .= show r.rrId,
        "workflow_id" .= show r.rrWorkflowId,
        "workflow_revision_id" .= show r.rrWorkflowRevisionId,
        "workspace_id" .= show r.rrWorkspaceId,
        "workspace_tip_id" .= fmap show r.rrWorkspaceTipId,
        "hwfl_run_id" .= r.rrHwflRunId,
        "status" .= r.rrStatus,
        "inputs" .= r.rrInputs,
        "provider" .= r.rrProviderName,
        "mode" .= r.rrMode,
        "skip_check" .= r.rrSkipCheck,
        "cost" .= r.rrCostEnabled,
        "client_request_id" .= r.rrClientRequestId,
        "error_code" .= r.rrErrorCode,
        "error_message" .= r.rrErrorMessage,
        "confirm_title" .= r.rrConfirmTitle,
        "confirm_detail" .= r.rrConfirmDetail,
        "choice_options" .= r.rrChoiceOptions,
        "outcome_summary" .= r.rrOutcomeSummary,
        "sandbox_path" .= r.rrSandboxPath,
        "started_at" .= r.rrStartedAt,
        "finished_at" .= r.rrFinishedAt,
        "created_at" .= r.rrCreatedAt,
        "updated_at" .= r.rrUpdatedAt
      ]

data CreateRunResult
  = CreateRunSync RunResponse
  | CreateRunAsync AsyncEnqueueResponse
  deriving stock (Eq, Show)

data RunRow = RunRow
  { rowId :: UUID,
    rowWorkflowId :: UUID,
    rowWorkflowRevisionId :: UUID,
    rowWorkspaceId :: UUID,
    rowWorkspaceTipId :: Maybe UUID,
    rowHwflRunId :: Maybe Text,
    rowStatus :: Text,
    rowInputs :: Aeson.Value,
    rowProviderName :: Text,
    rowMode :: Text,
    rowSkipCheck :: Bool,
    rowCostEnabled :: Bool,
    rowClientRequestId :: Maybe Text,
    rowErrorCode :: Maybe Text,
    rowErrorMessage :: Maybe Text,
    rowConfirmTitle :: Maybe Text,
    rowConfirmDetail :: Maybe Text,
    rowChoiceOptions :: Maybe [Text],
    rowOutcomeSummary :: Maybe Aeson.Value,
    rowSandboxPath :: Maybe Text,
    rowStartedAt :: Maybe UTCTime,
    rowFinishedAt :: Maybe UTCTime,
    rowCreatedAt :: UTCTime,
    rowUpdatedAt :: UTCTime
  }
  deriving stock (Eq, Show)

data RevisionInfo = RevisionInfo
  { riId :: UUID,
    riBlobId :: Text,
    riCheckStatus :: Text
  }
  deriving stock (Eq, Show)

data TipInfo = TipInfo
  { tiId :: UUID,
    tiBlobId :: Text
  }
  deriving stock (Eq, Show)

data RunError
  = RunNotFound
  | WorkflowNotFound
  | RevisionNotFound
  | WorkspaceNotFound
  | TipNotFound
  | ArtifactsNotFound
  | ValidationError Text Text
  | Conflict Text Text
  | CheckFailed Text
  | DriverFailed Text Text
  deriving stock (Eq, Show)

-- | Blob pointers + warm path for cold/warm inspect.
data InspectContext = InspectContext
  { icHwflRunId :: Text,
    icSandboxPath :: Maybe Text,
    icMetaBlobId :: Maybe Text,
    icSnapshotBlobId :: Maybe Text,
    icSpansBlobId :: Maybe Text
  }
  deriving stock (Eq, Show)

rowToResponse :: RunRow -> RunResponse
rowToResponse r =
  RunResponse
    { rrId = r.rowId,
      rrWorkflowId = r.rowWorkflowId,
      rrWorkflowRevisionId = r.rowWorkflowRevisionId,
      rrWorkspaceId = r.rowWorkspaceId,
      rrWorkspaceTipId = r.rowWorkspaceTipId,
      rrHwflRunId = r.rowHwflRunId,
      rrStatus = r.rowStatus,
      rrInputs = r.rowInputs,
      rrProviderName = r.rowProviderName,
      rrMode = r.rowMode,
      rrSkipCheck = r.rowSkipCheck,
      rrCostEnabled = r.rowCostEnabled,
      rrClientRequestId = r.rowClientRequestId,
      rrErrorCode = r.rowErrorCode,
      rrErrorMessage = r.rowErrorMessage,
      rrConfirmTitle = r.rowConfirmTitle,
      rrConfirmDetail = r.rowConfirmDetail,
      rrChoiceOptions = r.rowChoiceOptions,
      rrOutcomeSummary = r.rowOutcomeSummary,
      rrSandboxPath = r.rowSandboxPath,
      rrStartedAt = r.rowStartedAt,
      rrFinishedAt = r.rowFinishedAt,
      rrCreatedAt = r.rowCreatedAt,
      rrUpdatedAt = r.rowUpdatedAt
    }

--------------------------------------------------------------------------------
-- Public API

createAndStartRun ::
  Config ->
  Db ->
  BlobStore ->
  ObserverBus ->
  TenantId ->
  CreateRunRequest ->
  IO (Either RunError CreateRunResult)
createAndStartRun cfg db store bus tenant req = do
  case validateProviderName req.crrProvider of
    Left msg -> pure (Left (ValidationError "unsupported_provider" msg))
    Right () ->
      case parseMode req.crrMode of
        Left err -> pure (Left err)
        Right mode ->
          case inputsFromJson req.crrInputs of
            Left msg -> pure (Left (ValidationError "invalid_inputs" msg))
            Right inputs -> do
              case req.crrClientRequestId of
                Just cid -> do
                  mExisting <-
                    runSession db $
                      Session.statement
                        (unTenantId tenant, cid)
                        getByClientRequestStatement
                  case mExisting of
                    Just row -> pure (Right (CreateRunSync (rowToResponse row)))
                    Nothing ->
                      startFresh cfg db store bus tenant req mode inputs
                Nothing -> startFresh cfg db store bus tenant req mode inputs

listRuns :: Db -> TenantId -> IO [RunResponse]
listRuns db tenant = do
  rows <-
    runSession db $
      Session.statement (unTenantId tenant) listRunsStatement
  pure (map rowToResponse rows)

getRun :: Db -> TenantId -> UUID -> IO (Either RunError RunResponse)
getRun db tenant runId = do
  mRow <-
    runSession db $
      Session.statement (unTenantId tenant, runId) getRunStatement
  pure $ case mRow of
    Nothing -> Left RunNotFound
    Just row -> Right (rowToResponse row)

resumeRun ::
  Config ->
  Db ->
  BlobStore ->
  ObserverBus ->
  TenantId ->
  UUID ->
  IO (Either RunError RunResponse)
resumeRun cfg db store bus tenant runId = do
  mRow <-
    runSession db $
      Session.statement (unTenantId tenant, runId) getRunStatement
  case mRow of
    Nothing -> pure (Left RunNotFound)
    Just row ->
      case row.rowStatus of
        "paused" ->
          continueExisting cfg db store bus tenant row $ \ws hid provider catalog obs ->
            resumeDriver ws hid provider catalog obs
        "awaiting_confirm" ->
          pure $
            Left
              ( Conflict
                  "awaiting_confirm"
                  "run is awaiting confirm; call approve instead of resume"
              )
        "awaiting_choice" ->
          pure $
            Left
              ( Conflict
                  "awaiting_choice"
                  "run is awaiting choice; call choose instead of resume"
              )
        "awaiting_input" ->
          pure $
            Left
              ( Conflict
                  "awaiting_input"
                  "run is awaiting input; call reply instead of resume"
              )
        "awaiting_extend" ->
          pure $
            Left
              ( Conflict
                  "awaiting_extend"
                  "run is awaiting agent extend; call extend instead of resume"
              )
        other ->
          pure $
            Left
              ( Conflict
                  "conflict"
                  ("cannot resume run in status " <> other)
              )

stepRun ::
  Config ->
  Db ->
  BlobStore ->
  ObserverBus ->
  TenantId ->
  UUID ->
  IO (Either RunError RunResponse)
stepRun cfg db store bus tenant runId = do
  mRow <-
    runSession db $
      Session.statement (unTenantId tenant, runId) getRunStatement
  case mRow of
    Nothing -> pure (Left RunNotFound)
    Just row ->
      case row.rowStatus of
        "paused" ->
          continueExisting cfg db store bus tenant row $ \ws hid provider catalog obs ->
            stepDriver ws hid provider catalog obs
        "awaiting_confirm" ->
          pure $
            Left
              ( Conflict
                  "awaiting_confirm"
                  "run is awaiting confirm; call approve instead of step"
              )
        "awaiting_choice" ->
          pure $
            Left
              ( Conflict
                  "awaiting_choice"
                  "run is awaiting choice; call choose instead of step"
              )
        "awaiting_input" ->
          pure $
            Left
              ( Conflict
                  "awaiting_input"
                  "run is awaiting input; call reply instead of step"
              )
        "awaiting_extend" ->
          pure $
            Left
              ( Conflict
                  "awaiting_extend"
                  "run is awaiting agent extend; call extend instead of step"
              )
        other ->
          pure $
            Left
              ( Conflict
                  "conflict"
                  ("cannot step run in status " <> other)
              )

approveRun ::
  Config ->
  Db ->
  BlobStore ->
  ObserverBus ->
  TenantId ->
  UUID ->
  ApproveRequest ->
  Text ->
  IO (Either RunError RunResponse)
approveRun cfg db store bus tenant runId req actorLabel = do
  mRow <-
    runSession db $
      Session.statement (unTenantId tenant, runId) getRunStatement
  case mRow of
    Nothing -> pure (Left RunNotFound)
    Just row ->
      case row.rowStatus of
        "awaiting_confirm" ->
          case row.rowHwflRunId of
            Nothing ->
              pure $
                Left (DriverFailed "run_failed" "missing hwfl_run_id")
            Just hid -> do
              _ <-
                runSession db $
                  Session.statement
                    ( unTenantId tenant,
                      row.rowId,
                      hid,
                      req.arYes,
                      actorLabel,
                      row.rowConfirmTitle,
                      row.rowConfirmDetail
                    )
                    insertApproveEventStatement
              continueExisting cfg db store bus tenant row $ \ws hid' provider catalog obs ->
                approveDriver ws hid' req.arYes provider catalog obs
        "awaiting_extend" ->
          pure $
            Left
              ( Conflict
                  "awaiting_extend"
                  "run is awaiting agent extend; call extend instead of approve"
              )
        other ->
          pure $
            Left
              ( Conflict
                  "conflict"
                  ("cannot approve run in status " <> other)
              )

chooseRun ::
  Config ->
  Db ->
  BlobStore ->
  ObserverBus ->
  TenantId ->
  UUID ->
  ChooseRequest ->
  IO (Either RunError RunResponse)
chooseRun cfg db store bus tenant runId req = do
  mRow <-
    runSession db $
      Session.statement (unTenantId tenant, runId) getRunStatement
  case mRow of
    Nothing -> pure (Left RunNotFound)
    Just row ->
      case row.rowStatus of
        "awaiting_choice" ->
          case row.rowChoiceOptions of
            Just opts
              | req.crSelected `notElem` opts ->
                  pure $
                    Left
                      ( ValidationError
                          "invalid_choice"
                          ( "choice "
                              <> req.crSelected
                              <> " is not one of: "
                              <> T.intercalate ", " opts
                          )
                      )
            _ ->
              continueExisting cfg db store bus tenant row $ \ws hid provider catalog obs ->
                chooseDriver ws hid req.crSelected provider catalog obs
        "awaiting_extend" ->
          pure $
            Left
              ( Conflict
                  "awaiting_extend"
                  "run is awaiting agent extend; call extend instead of choose"
              )
        other ->
          pure $
            Left
              ( Conflict
                  "conflict"
                  ("cannot choose run in status " <> other)
              )

replyRun ::
  Config ->
  Db ->
  BlobStore ->
  ObserverBus ->
  TenantId ->
  UUID ->
  ReplyRequest ->
  IO (Either RunError RunResponse)
replyRun cfg db store bus tenant runId req = do
  mRow <-
    runSession db $
      Session.statement (unTenantId tenant, runId) getRunStatement
  case mRow of
    Nothing -> pure (Left RunNotFound)
    Just row ->
      case row.rowStatus of
        "awaiting_input" ->
          continueExisting cfg db store bus tenant row $ \ws hid provider catalog obs ->
            replyDriver ws hid req.rrText provider catalog obs
        "awaiting_extend" ->
          pure $
            Left
              ( Conflict
                  "awaiting_extend"
                  "run is awaiting agent extend; call extend instead of reply"
              )
        other ->
          pure $
            Left
              ( Conflict
                  "conflict"
                  ("cannot reply to run in status " <> other)
              )

extendRun ::
  Config ->
  Db ->
  BlobStore ->
  ObserverBus ->
  TenantId ->
  UUID ->
  ExtendRequest ->
  IO (Either RunError RunResponse)
extendRun cfg db store bus tenant runId req
  | req.erExtraRounds <= 0 =
      pure $
        Left
          ( ValidationError
              "invalid_extend"
              "extra_rounds must be a positive integer"
          )
  | otherwise = do
      mRow <-
        runSession db $
          Session.statement (unTenantId tenant, runId) getRunStatement
      case mRow of
        Nothing -> pure (Left RunNotFound)
        Just row ->
          case row.rowStatus of
            "awaiting_extend" ->
              continueExisting cfg db store bus tenant row $ \ws hid provider catalog obs ->
                extendDriver ws hid req.erExtraRounds provider catalog obs
            other ->
              pure $
                Left
                  ( Conflict
                      "conflict"
                      ("cannot extend run in status " <> other)
                  )

executeQueuedStart ::
  Config ->
  Db ->
  BlobStore ->
  ObserverBus ->
  TenantId ->
  UUID ->
  IO (Either RunError RunResponse)
executeQueuedStart cfg db store bus tenant runId = do
  mRow <-
    runSession db $
      Session.statement (unTenantId tenant, runId) getRunStatement
  case mRow of
    Nothing -> pure (Left RunNotFound)
    Just row ->
      case row.rowStatus of
        "queued" -> do
          case parseMode row.rowMode of
            Left err -> pure (Left err)
            Right mode ->
              case inputsFromJson row.rowInputs of
                Left msg -> pure (Left (ValidationError "invalid_inputs" msg))
                Right inputs -> do
                  mRev <-
                    resolveRevision
                      db
                      tenant
                      row.rowWorkflowId
                      (Just row.rowWorkflowRevisionId)
                  case mRev of
                    Left err -> pure (Left err)
                    Right rev -> do
                      mTip <-
                        resolveTip db tenant row.rowWorkspaceId row.rowWorkspaceTipId
                      case mTip of
                        Left err -> pure (Left err)
                        Right tipInfo ->
                          executeStart
                            cfg
                            db
                            store
                            bus
                            tenant
                            row
                            rev
                            tipInfo
                            inputs
                            mode
        other ->
          pure $
            Left
              ( Conflict
                  "conflict"
                  ("cannot start run in status " <> other)
              )

tearDownIdleSandboxes ::
  Config ->
  Db ->
  BlobStore ->
  TenantId ->
  IO Int
tearDownIdleSandboxes cfg db store tenant = do
  idle <-
    runSession db $
      Session.statement
        ( unTenantId tenant,
          fromIntegral cfg.cfgSandboxIdleTtlSec :: Int32
        )
        listIdleWarmRunsStatement
  mapM_ (tearDownIdleOne db store tenant) idle
  pure (length idle)

getRunMeta ::
  Config ->
  Db ->
  BlobStore ->
  TenantId ->
  UUID ->
  IO (Either RunError Aeson.Value)
getRunMeta cfg db store tenant runId =
  withInspectWorkspace cfg db store tenant runId $ \workspace hid -> do
    mMeta <- readMetaJson workspace hid
    pure $ case mMeta of
      Nothing -> Left ArtifactsNotFound
      Just v -> Right v

getRunSpans ::
  Config ->
  Db ->
  BlobStore ->
  TenantId ->
  UUID ->
  Maybe Text ->
  Maybe Text ->
  Maybe Int ->
  IO (Either RunError Aeson.Value)
getRunSpans cfg db store tenant runId namePrefix kind limit =
  withInspectWorkspace cfg db store tenant runId $ \workspace hid -> do
    spans <-
      readSpansJson
        workspace
        hid
        SpanFilter
          { sfNamePrefix = namePrefix,
            sfKind = kind,
            sfLimit = limit
          }
    pure (Right spans)

getRunSnapshot ::
  Config ->
  Db ->
  BlobStore ->
  TenantId ->
  UUID ->
  IO (Either RunError Aeson.Value)
getRunSnapshot cfg db store tenant runId =
  withInspectWorkspace cfg db store tenant runId $ \workspace hid -> do
    mSnap <- readRedactedSnapshotJson workspace hid
    pure $ case mSnap of
      Nothing -> Left ArtifactsNotFound
      Just v -> Right v

getRunShow ::
  Config ->
  Db ->
  BlobStore ->
  TenantId ->
  UUID ->
  Maybe Text ->
  Maybe Text ->
  IO (Either RunError Text)
getRunShow cfg db store tenant runId mMode mFilter =
  case parseShowMode mMode of
    Left msg -> pure (Left (ValidationError "invalid_mode" msg))
    Right mode ->
      withInspectWorkspace cfg db store tenant runId $ \workspace hid -> do
        result <- showDriver workspace hid mode mFilter
        pure $ case result of
          Left msg -> Left (DriverFailed "not_found" msg)
          Right text -> Right text

-- | Pack the live warm workspace (omitting @.hwfl/@). Does not create a tip
-- or change @workspace_tip_id@ / @current_tip_id@. Cold / torn-down runs
-- have no live tree — use the workspace tip download instead.
getRunWorkspaceArchive ::
  Db ->
  TenantId ->
  UUID ->
  IO (Either RunError BS.ByteString)
getRunWorkspaceArchive db tenant runId = do
  mRow <-
    runSession db $
      Session.statement (unTenantId tenant, runId) getRunStatement
  case mRow of
    Nothing -> pure (Left RunNotFound)
    Just row ->
      case row.rowSandboxPath of
        Nothing -> pure sandboxNotWarm
        Just path -> do
          let workspace = T.unpack path </> "workspace"
          exists <- doesDirectoryExist workspace
          if not exists
            then pure sandboxNotWarm
            else Right <$> packWorkspaceTipArchive workspace
  where
    sandboxNotWarm =
      Left
        ( Conflict
            "sandbox_not_warm"
            "run sandbox is not warm; download the workspace current tip instead"
        )

--------------------------------------------------------------------------------
-- Internals

parseMode :: Text -> Either RunError StepMode
parseMode = \case
  "run" -> Right StepRun
  "step" -> Right StepOnce
  other ->
    Left
      ( ValidationError
          "invalid_mode"
          ("mode must be run or step, got: " <> other)
      )

startFresh ::
  Config ->
  Db ->
  BlobStore ->
  ObserverBus ->
  TenantId ->
  CreateRunRequest ->
  StepMode ->
  [(Ident, Value)] ->
  IO (Either RunError CreateRunResult)
startFresh cfg db store bus tenant req mode inputs = do
  owned <-
    runSession db $
      Session.statement
        (unTenantId tenant, req.crrWorkflowId)
        workflowExistsStatement
  if not owned
    then pure (Left WorkflowNotFound)
    else do
      mRev <- resolveRevision db tenant req.crrWorkflowId req.crrWorkflowRevisionId
      case mRev of
        Left err -> pure (Left err)
        Right rev -> do
          if not req.crrSkipCheck && rev.riCheckStatus == "failed"
            then
              pure $
                Left
                  ( CheckFailed
                      "revision last check failed; re-check or set skip_check=true"
                  )
            else do
              wsOk <-
                runSession db $
                  Session.statement
                    (unTenantId tenant, req.crrWorkspaceId)
                    workspaceExistsStatement
              if not wsOk
                then pure (Left WorkspaceNotFound)
                else do
                  mTip <- resolveTip db tenant req.crrWorkspaceId req.crrWorkspaceTipId
                  case mTip of
                    Left err -> pure (Left err)
                    Right tipInfo -> do
                      runUuid <- nextRandom
                      let hwflRunId = "run-" <> T.pack (show runUuid)
                      row <-
                        runSession db $
                          Session.statement
                            ( unTenantId tenant,
                              runUuid,
                              req.crrWorkflowId,
                              rev.riId,
                              req.crrWorkspaceId,
                              fmap tiId tipInfo,
                              Just hwflRunId,
                              req.crrInputs,
                              req.crrProvider,
                              req.crrMode,
                              req.crrSkipCheck,
                              req.crrCost,
                              req.crrClientRequestId
                            )
                            insertRunStatement
                      if req.crrAsync
                        then do
                          jobId <-
                            enqueueJob
                              db
                              tenant
                              StartRun
                              (Just runUuid)
                              (object [])
                          pure $
                            Right
                              ( CreateRunAsync
                                  AsyncEnqueueResponse
                                    { aerRunId = runUuid,
                                      aerJobId = unJobId jobId,
                                      aerStatus = "queued"
                                    }
                              )
                        else do
                          resp <-
                            executeStart
                              cfg
                              db
                              store
                              bus
                              tenant
                              row
                              rev
                              tipInfo
                              inputs
                              mode
                          pure (CreateRunSync <$> resp)

resolveRevision ::
  Db ->
  TenantId ->
  UUID ->
  Maybe UUID ->
  IO (Either RunError RevisionInfo)
resolveRevision db tenant workflowId = \case
  Just revisionId -> do
    mRow <-
      runSession db $
        Session.statement
          (unTenantId tenant, workflowId, revisionId)
          getRevisionInfoStatement
    pure $ maybe (Left RevisionNotFound) Right mRow
  Nothing -> do
    mRow <-
      runSession db $
        Session.statement
          (unTenantId tenant, workflowId)
          latestRevisionInfoStatement
    pure $ maybe (Left RevisionNotFound) Right mRow

resolveTip ::
  Db ->
  TenantId ->
  UUID ->
  Maybe UUID ->
  IO (Either RunError (Maybe TipInfo))
resolveTip _ _ _ Nothing = pure (Right Nothing)
resolveTip db tenant workspaceId (Just tipId) = do
  mRow <-
    runSession db $
      Session.statement
        (unTenantId tenant, workspaceId, tipId)
        getTipInfoStatement
  pure $ case mRow of
    Nothing -> Left TipNotFound
    Just tip -> Right (Just tip)

executeStart ::
  Config ->
  Db ->
  BlobStore ->
  ObserverBus ->
  TenantId ->
  RunRow ->
  RevisionInfo ->
  Maybe TipInfo ->
  [(Ident, Value)] ->
  StepMode ->
  IO (Either RunError RunResponse)
executeStart cfg db store bus tenant row rev tipInfo inputs mode = do
  _ <-
    runSession db $
      Session.statement
        (unTenantId tenant, row.rowId, "starting" :: Text)
        updateStatusStatement
  revisionArchive <- store.bsGet (BlobId rev.riBlobId)
  tipArchive <- loadTipArchive store tipInfo
  warm <-
    ensureWarmRunSandbox
      cfg.cfgDataRoot
      tenant
      row.rowId
      revisionArchive
      tipArchive
      Nothing
  catalogPath <- resolveModelCatalog cfg.cfgModelCatalog warm.wsProjectDir
  providerResult <- resolveProvider catalogPath cfg.cfgLlmDump row.rowProviderName
  case providerResult of
    Left msg -> do
      tearDownSandbox warm.wsRoot
      pure (Left (ValidationError "unsupported_provider" msg))
    Right provider -> do
      let hwflRunId = fromMaybe ("run-" <> T.pack (show row.rowId)) row.rowHwflRunId
          observer = busObserver bus row.rowId hwflRunId
      _ <-
        runSession db $
          Session.statement
            ( unTenantId tenant,
              row.rowId,
              "running" :: Text,
              Just hwflRunId,
              Just (T.pack warm.wsRoot)
            )
            markRunningStatement
      result <-
        runDriver
          warm.wsProjectDir
          warm.wsWorkspaceDir
          inputs
          provider
          catalogPath
          row.rowSkipCheck
          row.rowCostEnabled
          mode
          (Just hwflRunId)
          observer
      case result of
        Left err -> finalizeDriverError db store tenant row warm err
        Right outcome -> finalizeOutcome db store tenant row warm outcome

continueExisting ::
  Config ->
  Db ->
  BlobStore ->
  ObserverBus ->
  TenantId ->
  RunRow ->
  (FilePath -> Text -> LlmProvider -> FilePath -> Observer -> IO RunOutcome) ->
  IO (Either RunError RunResponse)
continueExisting cfg db store bus tenant row drive = do
  case row.rowHwflRunId of
    Nothing ->
      pure $ Left (DriverFailed "run_failed" "missing hwfl_run_id")
    Just hid -> do
      revBlob <-
        runSession db $
          Session.statement
            (unTenantId tenant, row.rowWorkflowRevisionId)
            getRevisionBlobStatement
      case revBlob of
        Nothing -> pure (Left RevisionNotFound)
        Just blobId -> do
          tipInfo <-
            case row.rowWorkspaceTipId of
              Nothing -> pure (Right Nothing)
              Just tipId -> do
                mTip <-
                  runSession db $
                    Session.statement
                      (unTenantId tenant, row.rowWorkspaceId, tipId)
                      getTipInfoStatement
                pure $ case mTip of
                  Nothing -> Left TipNotFound
                  Just t -> Right (Just t)
          case tipInfo of
            Left err -> pure (Left err)
            Right tip -> do
              revisionArchive <- store.bsGet (BlobId blobId)
              tipArchive <- loadTipArchive store tip
              warm <-
                ensureWarmRunSandbox
                  cfg.cfgDataRoot
                  tenant
                  row.rowId
                  revisionArchive
                  tipArchive
                  (fmap T.unpack row.rowSandboxPath)
              when warm.wsRematerialized $ do
                mCtx <-
                  runSession db $
                    Session.statement
                      (unTenantId tenant, row.rowId)
                      getInspectContextStatement
                case mCtx of
                  Just (_, _, meta, snap, spans) ->
                    restoreRunStoreArtifacts store warm hid meta snap spans
                  _ -> pure ()
              catalogPath <- resolveModelCatalog cfg.cfgModelCatalog warm.wsProjectDir
              providerResult <- resolveProvider catalogPath cfg.cfgLlmDump row.rowProviderName
              case providerResult of
                Left msg -> do
                  tearDownSandbox warm.wsRoot
                  pure (Left (ValidationError "unsupported_provider" msg))
                Right provider -> do
                  let observer = busObserver bus row.rowId hid
                  _ <-
                    runSession db $
                      Session.statement
                        ( unTenantId tenant,
                          row.rowId,
                          "running" :: Text,
                          Just hid,
                          Just (T.pack warm.wsRoot)
                        )
                        markRunningStatement
                  outcome <- drive warm.wsWorkspaceDir hid provider catalogPath observer
                  finalizeOutcome db store tenant row warm outcome

tearDownIdleOne ::
  Db ->
  BlobStore ->
  TenantId ->
  (UUID, Text, Text) ->
  IO ()
tearDownIdleOne db store tenant (runId, sandboxPath, hwflRunId) = do
  let root = T.unpack sandboxPath
      warm =
        WarmSandbox
          { wsRoot = root,
            wsProjectDir = root </> "project",
            wsWorkspaceDir = root </> "workspace",
            wsRematerialized = False
          }
      row = checkpointRunRow runId hwflRunId
  checkpointArtifacts db store tenant warm row
  tearDownSandbox warm.wsRoot
  _ <-
    runSession db $
      Session.statement (unTenantId tenant, runId) clearSandboxPathStatement
  pure ()

-- | Minimal row for checkpointArtifacts (only rowId + rowHwflRunId matter).
checkpointRunRow :: UUID -> Text -> RunRow
checkpointRunRow runId hwflRunId =
  RunRow
    { rowId = runId,
      rowWorkflowId = nil,
      rowWorkflowRevisionId = nil,
      rowWorkspaceId = nil,
      rowWorkspaceTipId = Nothing,
      rowHwflRunId = Just hwflRunId,
      rowStatus = "",
      rowInputs = object [],
      rowProviderName = "",
      rowMode = "",
      rowSkipCheck = False,
      rowCostEnabled = False,
      rowClientRequestId = Nothing,
      rowErrorCode = Nothing,
      rowErrorMessage = Nothing,
      rowConfirmTitle = Nothing,
      rowConfirmDetail = Nothing,
      rowChoiceOptions = Nothing,
      rowOutcomeSummary = Nothing,
      rowSandboxPath = Nothing,
      rowStartedAt = Nothing,
      rowFinishedAt = Nothing,
      rowCreatedAt = epochUtc,
      rowUpdatedAt = epochUtc
    }
  where
    epochUtc = UTCTime (ModifiedJulianDay 0) 0

loadTipArchive :: BlobStore -> Maybe TipInfo -> IO (Maybe BS.ByteString)
loadTipArchive _ Nothing = pure Nothing
loadTipArchive store (Just tip) = Just <$> store.bsGet (BlobId tip.tiBlobId)

finalizeDriverError ::
  Db ->
  BlobStore ->
  TenantId ->
  RunRow ->
  WarmSandbox ->
  DriverError ->
  IO (Either RunError RunResponse)
finalizeDriverError db store tenant row warm err = do
  let code = case err of
        DeProject {} -> "check_failed"
        DeParse {} -> "parse_failed"
        DeModule {} -> "check_failed"
      message = renderDriverError err
  _ <- checkpointArtifacts db store tenant warm row
  tipOk <- persistTerminalWorkspaceTip db store tenant row warm
  when tipOk $ tearDownSandbox warm.wsRoot
  updated <-
    runSession db $
      Session.statement
        ( unTenantId tenant,
          row.rowId,
          "failed" :: Text,
          Just code,
          Just message,
          Nothing :: Maybe Text,
          Nothing :: Maybe Text,
          Nothing :: Maybe Aeson.Value,
          Just (object ["error" .= message]),
          if tipOk then Nothing else Just (T.pack warm.wsRoot),
          True
        )
        finalizeRunStatement
  pure $ case code of
    "check_failed" -> Left (CheckFailed message)
    "parse_failed" -> Left (CheckFailed message)
    _ ->
      case updated of
        Nothing -> Left RunNotFound
        Just r -> Right (rowToResponse r)

finalizeOutcome ::
  Db ->
  BlobStore ->
  TenantId ->
  RunRow ->
  WarmSandbox ->
  RunOutcome ->
  IO (Either RunError RunResponse)
finalizeOutcome db store tenant row warm outcome = do
  let status = outcomeStatus outcome
      (confirmTitle, confirmDetail, choiceOptions) = outcomePauseFields outcome
      summary = outcomeSummary outcome
      hwflRunId = outcomeHwflRunId outcome
      mErr = outcomeError outcome
      (errCode, errMsg) = case mErr of
        Just (c, m) -> (Just c, Just m)
        Nothing -> (Nothing, Nothing)
      terminal = status `elem` ["completed", "failed", "cancelled"]
  _ <- checkpointArtifacts db store tenant warm row {rowHwflRunId = Just hwflRunId}
  tipOk <-
    if terminal
      then persistTerminalWorkspaceTip db store tenant row warm
      else pure True
  when (terminal && tipOk) $ tearDownSandbox warm.wsRoot
  updated <-
    runSession db $
      Session.statement
        ( unTenantId tenant,
          row.rowId,
          status,
          errCode,
          errMsg,
          confirmTitle,
          confirmDetail,
          fmap toJSON choiceOptions,
          summary,
          if terminal && tipOk then Nothing else Just (T.pack warm.wsRoot),
          terminal
        )
        finalizeRunStatement
  -- Keep hwfl_run_id set
  _ <-
    runSession db $
      Session.statement
        (unTenantId tenant, row.rowId, hwflRunId)
        setHwflRunIdStatement
  pure $ case updated of
    Nothing -> Left RunNotFound
    Just r -> Right (rowToResponse r {rowHwflRunId = Just hwflRunId})

-- | Pack the warm workspace into a new tip (excluding @.hwfl/@), link it as
-- @result_workspace_tip_id@ / current tip, then report whether tear-down is
-- safe. On pack/DB failure returns False so the sandbox stays on disk.
persistTerminalWorkspaceTip ::
  Db ->
  BlobStore ->
  TenantId ->
  RunRow ->
  WarmSandbox ->
  IO Bool
persistTerminalWorkspaceTip db store tenant row warm = do
  packed <- try @SomeException (packWorkspaceTipArchive warm.wsWorkspaceDir)
  case packed of
    Left _ -> pure False
    Right archive -> do
      tipResult <-
        try @SomeException $
          createTipFromArchiveWithParent
            db
            store
            tenant
            row.rowWorkspaceId
            row.rowWorkspaceTipId
            archive
      case tipResult of
        Left _ -> pure False
        Right (Left _) -> pure False
        Right (Right tip) -> do
          linkResult <-
            try @SomeException $
              runSession db $
                Session.statement
                  (unTenantId tenant, row.rowId, tip.tresId)
                  setResultWorkspaceTipStatement
          case linkResult of
            Left _ -> pure False
            Right () -> pure True

-- | Persist meta / snapshot / spans into BlobStore and update run pointers.
checkpointArtifacts ::
  Db ->
  BlobStore ->
  TenantId ->
  WarmSandbox ->
  RunRow ->
  IO ()
checkpointArtifacts db store tenant warm row = do
  case row.rowHwflRunId of
    Nothing -> pure ()
    Just hid -> do
      let runDir =
            warm.wsWorkspaceDir </> ".hwfl" </> "runs" </> T.unpack hid
          metaPath = runDir </> "meta.json"
          snapPath = runDir </> "snapshot.json"
          spansPath = runDir </> "spans.jsonl"
      metaBlob <- putFileIfExists store metaPath
      snapBlob <- putFileIfExists store snapPath
      spansBlob <- putFileIfExists store spansPath
      snapSeq <- readSnapshotSeq snapPath
      _ <-
        runSession db $
          Session.statement
            ( unTenantId tenant,
              row.rowId,
              fmap unBlobId metaBlob,
              fmap unBlobId snapBlob,
              fmap unBlobId spansBlob,
              snapSeq
            )
            updateArtifactsStatement
      pure ()

putFileIfExists :: BlobStore -> FilePath -> IO (Maybe BlobId)
putFileIfExists store path = do
  exists <- doesFileExist path
  if exists
    then Just <$> (BS.readFile path >>= store.bsPut)
    else pure Nothing

readSnapshotSeq :: FilePath -> IO (Maybe Int32)
readSnapshotSeq path = do
  exists <- doesFileExist path
  if not exists
    then pure Nothing
    else do
      bs <- BS.readFile path
      pure $ case Aeson.decodeStrict bs of
        Just (Aeson.Object o) ->
          case KM.lookup "seq" o of
            Just (Aeson.Number n) -> Just (truncate n)
            _ -> Nothing
        _ -> Nothing

withInspectWorkspace ::
  Config ->
  Db ->
  BlobStore ->
  TenantId ->
  UUID ->
  (FilePath -> Text -> IO (Either RunError a)) ->
  IO (Either RunError a)
withInspectWorkspace cfg db store tenant runId action = do
  mRow <-
    runSession db $
      Session.statement (unTenantId tenant, runId) getInspectContextStatement
  case mRow of
    Nothing -> pure (Left RunNotFound)
    Just (Nothing, _, _, _, _) ->
      pure (Left ArtifactsNotFound)
    Just (Just hid, sandbox, meta, snap, spans) -> do
      let ctx =
            InspectContext
              { icHwflRunId = hid,
                icSandboxPath = sandbox,
                icMetaBlobId = meta,
                icSnapshotBlobId = snap,
                icSpansBlobId = spans
              }
      warmOk <- warmWorkspaceAvailable ctx
      if warmOk
        then
          let workspace = T.unpack (fromMaybe "" ctx.icSandboxPath) </> "workspace"
           in action workspace ctx.icHwflRunId
        else restoreAndInspect cfg store ctx action

warmWorkspaceAvailable :: InspectContext -> IO Bool
warmWorkspaceAvailable ctx =
  case ctx.icSandboxPath of
    Nothing -> pure False
    Just path -> do
      let runDir =
            T.unpack path
              </> "workspace"
              </> ".hwfl"
              </> "runs"
              </> T.unpack ctx.icHwflRunId
      doesDirectoryExist runDir

restoreAndInspect ::
  Config ->
  BlobStore ->
  InspectContext ->
  (FilePath -> Text -> IO (Either RunError a)) ->
  IO (Either RunError a)
restoreAndInspect cfg store ctx action = do
  case (ctx.icMetaBlobId, ctx.icSnapshotBlobId) of
    (Nothing, Nothing) -> pure (Left ArtifactsNotFound)
    _ -> do
      uid <- nextRandom
      let root = cfg.cfgDataRoot </> "inspect" </> show uid
          runDir =
            root
              </> ".hwfl"
              </> "runs"
              </> T.unpack ctx.icHwflRunId
      bracket
        (createDirectoryIfMissing True runDir >> pure root)
        removePathForcibly
        ( \workspace -> do
            writeBlobFile store ctx.icMetaBlobId (runDir </> "meta.json")
            writeBlobFile store ctx.icSnapshotBlobId (runDir </> "snapshot.json")
            writeBlobFile store ctx.icSpansBlobId (runDir </> "spans.jsonl")
            action workspace ctx.icHwflRunId
        )

writeBlobFile :: BlobStore -> Maybe Text -> FilePath -> IO ()
writeBlobFile _ Nothing _ = pure ()
writeBlobFile store (Just blobId) path = do
  bytes <- store.bsGet (BlobId blobId)
  BS.writeFile path bytes

--------------------------------------------------------------------------------
-- Statements

runRowDecoder :: D.Row RunRow
runRowDecoder =
  RunRow
    <$> D.column (D.nonNullable D.uuid)
    <*> D.column (D.nonNullable D.uuid)
    <*> D.column (D.nonNullable D.uuid)
    <*> D.column (D.nonNullable D.uuid)
    <*> D.column (D.nullable D.uuid)
    <*> D.column (D.nullable D.text)
    <*> D.column (D.nonNullable D.text)
    <*> D.column (D.nonNullable D.jsonb)
    <*> D.column (D.nonNullable D.text)
    <*> D.column (D.nonNullable D.text)
    <*> D.column (D.nonNullable D.bool)
    <*> D.column (D.nonNullable D.bool)
    <*> D.column (D.nullable D.text)
    <*> D.column (D.nullable D.text)
    <*> D.column (D.nullable D.text)
    <*> D.column (D.nullable D.text)
    <*> D.column (D.nullable D.text)
    <*> (decodeChoiceOptions <$> D.column (D.nullable D.jsonb))
    <*> D.column (D.nullable D.jsonb)
    <*> D.column (D.nullable D.text)
    <*> D.column (D.nullable D.timestamptz)
    <*> D.column (D.nullable D.timestamptz)
    <*> D.column (D.nonNullable D.timestamptz)
    <*> D.column (D.nonNullable D.timestamptz)

decodeChoiceOptions :: Maybe Aeson.Value -> Maybe [Text]
decodeChoiceOptions = \case
  Nothing -> Nothing
  Just v -> case Aeson.fromJSON v of
    Success xs -> Just xs
    Error _ -> Nothing

runSelectCols :: Text
runSelectCols =
  "id, workflow_id, workflow_revision_id, workspace_id, workspace_tip_id, \
  \hwfl_run_id, status, inputs, provider_name, mode, skip_check, cost_enabled, \
  \client_request_id, error_code, error_message, confirm_title, confirm_detail, \
  \choice_options, outcome_summary, sandbox_path, started_at, finished_at, \
  \created_at, updated_at"

insertRunStatement ::
  Statement.Statement
    ( UUID,
      UUID,
      UUID,
      UUID,
      UUID,
      Maybe UUID,
      Maybe Text,
      Aeson.Value,
      Text,
      Text,
      Bool,
      Bool,
      Maybe Text
    )
    RunRow
insertRunStatement =
  Statement.preparable
    ( "INSERT INTO runs ( \
      \  id, tenant_id, workflow_id, workflow_revision_id, workspace_id, \
      \  workspace_tip_id, hwfl_run_id, status, inputs, provider_name, mode, \
      \  skip_check, cost_enabled, client_request_id \
      \) VALUES ( \
      \  $2, $1, $3, $4, $5, $6, $7, 'queued', $8, $9, $10, $11, $12, $13 \
      \) RETURNING "
        <> runSelectCols
    )
    ( ((\(a, _, _, _, _, _, _, _, _, _, _, _, _) -> a) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, b, _, _, _, _, _, _, _, _, _, _, _) -> b) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, _, c, _, _, _, _, _, _, _, _, _, _) -> c) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, _, _, d, _, _, _, _, _, _, _, _, _) -> d) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, _, _, _, e, _, _, _, _, _, _, _, _) -> e) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, _, _, _, _, f, _, _, _, _, _, _, _) -> f) >$< E.param (E.nullable E.uuid))
        <> ((\(_, _, _, _, _, _, g, _, _, _, _, _, _) -> g) >$< E.param (E.nullable E.text))
        <> ((\(_, _, _, _, _, _, _, h, _, _, _, _, _) -> h) >$< E.param (E.nonNullable E.jsonb))
        <> ((\(_, _, _, _, _, _, _, _, i, _, _, _, _) -> i) >$< E.param (E.nonNullable E.text))
        <> ((\(_, _, _, _, _, _, _, _, _, j, _, _, _) -> j) >$< E.param (E.nonNullable E.text))
        <> ((\(_, _, _, _, _, _, _, _, _, _, k, _, _) -> k) >$< E.param (E.nonNullable E.bool))
        <> ((\(_, _, _, _, _, _, _, _, _, _, _, l, _) -> l) >$< E.param (E.nonNullable E.bool))
        <> ((\(_, _, _, _, _, _, _, _, _, _, _, _, m) -> m) >$< E.param (E.nullable E.text))
    )
    (D.singleRow runRowDecoder)

listRunsStatement :: Statement.Statement UUID [RunRow]
listRunsStatement =
  Statement.preparable
    ( "SELECT "
        <> runSelectCols
        <> " FROM runs \
           \WHERE tenant_id = $1 AND deleted_at IS NULL \
           \ORDER BY created_at DESC"
    )
    (E.param (E.nonNullable E.uuid))
    (D.rowList runRowDecoder)

getRunStatement :: Statement.Statement (UUID, UUID) (Maybe RunRow)
getRunStatement =
  Statement.preparable
    ( "SELECT "
        <> runSelectCols
        <> " FROM runs \
           \WHERE tenant_id = $1 AND id = $2 AND deleted_at IS NULL"
    )
    ( (fst >$< E.param (E.nonNullable E.uuid))
        <> (snd >$< E.param (E.nonNullable E.uuid))
    )
    (D.rowMaybe runRowDecoder)

getByClientRequestStatement :: Statement.Statement (UUID, Text) (Maybe RunRow)
getByClientRequestStatement =
  Statement.preparable
    ( "SELECT "
        <> runSelectCols
        <> " FROM runs \
           \WHERE tenant_id = $1 AND client_request_id = $2 AND deleted_at IS NULL"
    )
    ( (fst >$< E.param (E.nonNullable E.uuid))
        <> (snd >$< E.param (E.nonNullable E.text))
    )
    (D.rowMaybe runRowDecoder)

workflowExistsStatement :: Statement.Statement (UUID, UUID) Bool
workflowExistsStatement =
  Statement.preparable
    "SELECT EXISTS ( \
    \  SELECT 1 FROM workflows \
    \  WHERE tenant_id = $1 AND id = $2 AND deleted_at IS NULL \
    \)"
    ( (fst >$< E.param (E.nonNullable E.uuid))
        <> (snd >$< E.param (E.nonNullable E.uuid))
    )
    (D.singleRow (D.column (D.nonNullable D.bool)))

workspaceExistsStatement :: Statement.Statement (UUID, UUID) Bool
workspaceExistsStatement =
  Statement.preparable
    "SELECT EXISTS ( \
    \  SELECT 1 FROM workspaces \
    \  WHERE tenant_id = $1 AND id = $2 AND deleted_at IS NULL \
    \)"
    ( (fst >$< E.param (E.nonNullable E.uuid))
        <> (snd >$< E.param (E.nonNullable E.uuid))
    )
    (D.singleRow (D.column (D.nonNullable D.bool)))

getRevisionInfoStatement ::
  Statement.Statement (UUID, UUID, UUID) (Maybe RevisionInfo)
getRevisionInfoStatement =
  Statement.preparable
    "SELECT id, blob_id, check_status \
    \FROM workflow_revisions \
    \WHERE tenant_id = $1 AND workflow_id = $2 AND id = $3"
    ( ((\(a, _, _) -> a) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, b, _) -> b) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, _, c) -> c) >$< E.param (E.nonNullable E.uuid))
    )
    ( D.rowMaybe $
        RevisionInfo
          <$> D.column (D.nonNullable D.uuid)
          <*> D.column (D.nonNullable D.text)
          <*> D.column (D.nonNullable D.text)
    )

latestRevisionInfoStatement :: Statement.Statement (UUID, UUID) (Maybe RevisionInfo)
latestRevisionInfoStatement =
  Statement.preparable
    "SELECT id, blob_id, check_status \
    \FROM workflow_revisions \
    \WHERE tenant_id = $1 AND workflow_id = $2 \
    \ORDER BY created_at DESC LIMIT 1"
    ( (fst >$< E.param (E.nonNullable E.uuid))
        <> (snd >$< E.param (E.nonNullable E.uuid))
    )
    ( D.rowMaybe $
        RevisionInfo
          <$> D.column (D.nonNullable D.uuid)
          <*> D.column (D.nonNullable D.text)
          <*> D.column (D.nonNullable D.text)
    )

getRevisionBlobStatement :: Statement.Statement (UUID, UUID) (Maybe Text)
getRevisionBlobStatement =
  Statement.preparable
    "SELECT blob_id FROM workflow_revisions \
    \WHERE tenant_id = $1 AND id = $2"
    ( (fst >$< E.param (E.nonNullable E.uuid))
        <> (snd >$< E.param (E.nonNullable E.uuid))
    )
    (D.rowMaybe (D.column (D.nonNullable D.text)))

getTipInfoStatement :: Statement.Statement (UUID, UUID, UUID) (Maybe TipInfo)
getTipInfoStatement =
  Statement.preparable
    "SELECT id, blob_id FROM workspace_tips \
    \WHERE tenant_id = $1 AND workspace_id = $2 AND id = $3"
    ( ((\(a, _, _) -> a) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, b, _) -> b) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, _, c) -> c) >$< E.param (E.nonNullable E.uuid))
    )
    ( D.rowMaybe $
        TipInfo
          <$> D.column (D.nonNullable D.uuid)
          <*> D.column (D.nonNullable D.text)
    )

updateStatusStatement :: Statement.Statement (UUID, UUID, Text) ()
updateStatusStatement =
  Statement.preparable
    "UPDATE runs SET status = $3, updated_at = now() \
    \WHERE tenant_id = $1 AND id = $2"
    ( ((\(a, _, _) -> a) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, b, _) -> b) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, _, c) -> c) >$< E.param (E.nonNullable E.text))
    )
    D.noResult

markRunningStatement ::
  Statement.Statement (UUID, UUID, Text, Maybe Text, Maybe Text) ()
markRunningStatement =
  Statement.preparable
    "UPDATE runs SET \
    \  status = $3, \
    \  hwfl_run_id = COALESCE($4, hwfl_run_id), \
    \  sandbox_path = $5, \
    \  started_at = COALESCE(started_at, now()), \
    \  updated_at = now() \
    \WHERE tenant_id = $1 AND id = $2"
    ( ((\(a, _, _, _, _) -> a) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, b, _, _, _) -> b) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, _, c, _, _) -> c) >$< E.param (E.nonNullable E.text))
        <> ((\(_, _, _, d, _) -> d) >$< E.param (E.nullable E.text))
        <> ((\(_, _, _, _, e) -> e) >$< E.param (E.nullable E.text))
    )
    D.noResult

finalizeRunStatement ::
  Statement.Statement
    ( UUID,
      UUID,
      Text,
      Maybe Text,
      Maybe Text,
      Maybe Text,
      Maybe Text,
      Maybe Aeson.Value,
      Maybe Aeson.Value,
      Maybe Text,
      Bool
    )
    (Maybe RunRow)
finalizeRunStatement =
  Statement.preparable
    ( "UPDATE runs SET \
      \  status = $3, \
      \  error_code = $4, \
      \  error_message = $5, \
      \  confirm_title = $6, \
      \  confirm_detail = $7, \
      \  choice_options = $8, \
      \  outcome_summary = $9, \
      \  sandbox_path = $10, \
      \  finished_at = CASE WHEN $11 THEN now() ELSE finished_at END, \
      \  updated_at = now() \
      \WHERE tenant_id = $1 AND id = $2 \
      \RETURNING "
        <> runSelectCols
    )
    ( ((\(a, _, _, _, _, _, _, _, _, _, _) -> a) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, b, _, _, _, _, _, _, _, _, _) -> b) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, _, c, _, _, _, _, _, _, _, _) -> c) >$< E.param (E.nonNullable E.text))
        <> ((\(_, _, _, d, _, _, _, _, _, _, _) -> d) >$< E.param (E.nullable E.text))
        <> ((\(_, _, _, _, e, _, _, _, _, _, _) -> e) >$< E.param (E.nullable E.text))
        <> ((\(_, _, _, _, _, f, _, _, _, _, _) -> f) >$< E.param (E.nullable E.text))
        <> ((\(_, _, _, _, _, _, g, _, _, _, _) -> g) >$< E.param (E.nullable E.text))
        <> ((\(_, _, _, _, _, _, _, h, _, _, _) -> h) >$< E.param (E.nullable E.jsonb))
        <> ((\(_, _, _, _, _, _, _, _, i, _, _) -> i) >$< E.param (E.nullable E.jsonb))
        <> ((\(_, _, _, _, _, _, _, _, _, j, _) -> j) >$< E.param (E.nullable E.text))
        <> ((\(_, _, _, _, _, _, _, _, _, _, k) -> k) >$< E.param (E.nonNullable E.bool))
    )
    (D.rowMaybe runRowDecoder)

setHwflRunIdStatement :: Statement.Statement (UUID, UUID, Text) ()
setHwflRunIdStatement =
  Statement.preparable
    "UPDATE runs SET hwfl_run_id = $3, updated_at = now() \
    \WHERE tenant_id = $1 AND id = $2"
    ( ((\(a, _, _) -> a) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, b, _) -> b) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, _, c) -> c) >$< E.param (E.nonNullable E.text))
    )
    D.noResult

setResultWorkspaceTipStatement :: Statement.Statement (UUID, UUID, UUID) ()
setResultWorkspaceTipStatement =
  Statement.preparable
    "UPDATE runs SET result_workspace_tip_id = $3, updated_at = now() \
    \WHERE tenant_id = $1 AND id = $2"
    ( ((\(a, _, _) -> a) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, b, _) -> b) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, _, c) -> c) >$< E.param (E.nonNullable E.uuid))
    )
    D.noResult

insertApproveEventStatement ::
  Statement.Statement
    (UUID, UUID, Text, Bool, Text, Maybe Text, Maybe Text)
    ()
insertApproveEventStatement =
  Statement.preparable
    "INSERT INTO approve_events \
    \  (tenant_id, run_id, hwfl_run_id, approved, actor_label, confirm_title, confirm_detail) \
    \VALUES ($1, $2, $3, $4, $5, $6, $7)"
    ( ((\(a, _, _, _, _, _, _) -> a) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, b, _, _, _, _, _) -> b) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, _, c, _, _, _, _) -> c) >$< E.param (E.nonNullable E.text))
        <> ((\(_, _, _, d, _, _, _) -> d) >$< E.param (E.nonNullable E.bool))
        <> ((\(_, _, _, _, e, _, _) -> e) >$< E.param (E.nonNullable E.text))
        <> ((\(_, _, _, _, _, f, _) -> f) >$< E.param (E.nullable E.text))
        <> ((\(_, _, _, _, _, _, g) -> g) >$< E.param (E.nullable E.text))
    )
    D.noResult

updateArtifactsStatement ::
  Statement.Statement
    (UUID, UUID, Maybe Text, Maybe Text, Maybe Text, Maybe Int32)
    ()
updateArtifactsStatement =
  Statement.preparable
    "UPDATE runs SET \
    \  meta_blob_id = COALESCE($3, meta_blob_id), \
    \  snapshot_blob_id = COALESCE($4, snapshot_blob_id), \
    \  spans_blob_id = COALESCE($5, spans_blob_id), \
    \  snapshot_seq = COALESCE($6, snapshot_seq), \
    \  updated_at = now() \
    \WHERE tenant_id = $1 AND id = $2"
    ( ((\(a, _, _, _, _, _) -> a) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, b, _, _, _, _) -> b) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, _, c, _, _, _) -> c) >$< E.param (E.nullable E.text))
        <> ((\(_, _, _, d, _, _) -> d) >$< E.param (E.nullable E.text))
        <> ((\(_, _, _, _, e, _) -> e) >$< E.param (E.nullable E.text))
        <> ((\(_, _, _, _, _, f) -> f) >$< E.param (E.nullable E.int4))
    )
    D.noResult

getInspectContextStatement ::
  Statement.Statement
    (UUID, UUID)
    (Maybe (Maybe Text, Maybe Text, Maybe Text, Maybe Text, Maybe Text))
getInspectContextStatement =
  Statement.preparable
    "SELECT hwfl_run_id, sandbox_path, meta_blob_id, snapshot_blob_id, spans_blob_id \
    \FROM runs \
    \WHERE tenant_id = $1 AND id = $2 AND deleted_at IS NULL"
    ( (fst >$< E.param (E.nonNullable E.uuid))
        <> (snd >$< E.param (E.nonNullable E.uuid))
    )
    ( D.rowMaybe $
        (,,,,)
          <$> D.column (D.nullable D.text)
          <*> D.column (D.nullable D.text)
          <*> D.column (D.nullable D.text)
          <*> D.column (D.nullable D.text)
          <*> D.column (D.nullable D.text)
    )

listIdleWarmRunsStatement :: Statement.Statement (UUID, Int32) [(UUID, Text, Text)]
listIdleWarmRunsStatement =
  Statement.preparable
    "SELECT id, sandbox_path, hwfl_run_id \
    \FROM runs \
    \WHERE tenant_id = $1 AND deleted_at IS NULL \
    \AND status IN ('paused','awaiting_confirm','awaiting_choice','awaiting_input','awaiting_extend') \
    \AND sandbox_path IS NOT NULL AND hwfl_run_id IS NOT NULL \
    \AND updated_at < now() - make_interval(secs => $2)"
    ( (fst >$< E.param (E.nonNullable E.uuid))
        <> (snd >$< E.param (E.nonNullable E.int4))
    )
    ( D.rowList $
        (,,)
          <$> D.column (D.nonNullable D.uuid)
          <*> D.column (D.nonNullable D.text)
          <*> D.column (D.nonNullable D.text)
    )

clearSandboxPathStatement :: Statement.Statement (UUID, UUID) ()
clearSandboxPathStatement =
  Statement.preparable
    "UPDATE runs SET sandbox_path = NULL, updated_at = now() \
    \WHERE tenant_id = $1 AND id = $2"
    ( (fst >$< E.param (E.nonNullable E.uuid))
        <> (snd >$< E.param (E.nonNullable E.uuid))
    )
    D.noResult
