-- | Run persistence and sync driver orchestration (Phase 1).
module HwflServer.Runs
  ( RunId (..),
    CreateRunRequest (..),
    ApproveRequest (..),
    RunResponse (..),
    RunError (..),
    createAndStartRun,
    listRuns,
    getRun,
    resumeRun,
    approveRun,
  )
where

import Data.Aeson (FromJSON (..), ToJSON (..), object, withObject, (.:), (.:?), (.=))
import Data.Aeson qualified as Aeson
import Data.ByteString qualified as BS
import Data.Functor.Contravariant ((>$<))
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime)
import Data.UUID (UUID)
import Data.UUID.V4 (nextRandom)
import Hasql.Decoders qualified as D
import Hasql.Encoders qualified as E
import Hasql.Session qualified as Session
import Hasql.Statement qualified as Statement
import Hwfl.Ast.Name (Ident)
import Hwfl.Driver (DriverError (..), RunOutcome, renderDriverError)
import Hwfl.Eval.Value (Value)
import Hwfl.Llm.Provider (LlmProvider)
import Hwfl.Runtime.Eval (StepMode (..))
import HwflServer.BlobStore (BlobId (..), BlobStore (..))
import HwflServer.Config (Config (..))
import HwflServer.Db (Db, TenantId (..), runSession)
import HwflServer.Hwfl.Bridge
  ( approveDriver,
    inputsFromJson,
    outcomeConfirm,
    outcomeError,
    outcomeHwflRunId,
    outcomeStatus,
    outcomeSummary,
    resolveProvider,
    resumeDriver,
    runDriver,
  )
import HwflServer.Sandbox
  ( WarmSandbox (..),
    ensureWarmRunSandbox,
    tearDownSandbox,
  )
import System.Directory (doesFileExist)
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
    asyncFlag <- fromMaybe False <$> o .:? "async"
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

data ApproveRequest = ApproveRequest
  { arYes :: Bool
  }
  deriving stock (Eq, Show)

instance FromJSON ApproveRequest where
  parseJSON = withObject "ApproveRequest" $ \o ->
    ApproveRequest <$> o .: "yes"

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
        "outcome_summary" .= r.rrOutcomeSummary,
        "sandbox_path" .= r.rrSandboxPath,
        "started_at" .= r.rrStartedAt,
        "finished_at" .= r.rrFinishedAt,
        "created_at" .= r.rrCreatedAt,
        "updated_at" .= r.rrUpdatedAt
      ]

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
  | ValidationError Text Text
  | Conflict Text Text
  | CheckFailed Text
  | DriverFailed Text Text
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
  TenantId ->
  CreateRunRequest ->
  IO (Either RunError RunResponse)
createAndStartRun cfg db store tenant req = do
  if req.crrAsync
    then
      pure $
        Left
          ( ValidationError
              "async_not_supported"
              "async runs require Phase 2; set async=false for sync mock runs"
          )
    else case parseMode req.crrMode of
      Left err -> pure (Left err)
      Right mode -> case resolveProvider req.crrProvider of
        Left msg -> pure (Left (ValidationError "unsupported_provider" msg))
        Right provider -> case inputsFromJson req.crrInputs of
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
                  Just row -> pure (Right (rowToResponse row))
                  Nothing -> startFresh cfg db store tenant req mode provider inputs
              Nothing -> startFresh cfg db store tenant req mode provider inputs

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
  TenantId ->
  UUID ->
  IO (Either RunError RunResponse)
resumeRun cfg db store tenant runId = do
  mRow <-
    runSession db $
      Session.statement (unTenantId tenant, runId) getRunStatement
  case mRow of
    Nothing -> pure (Left RunNotFound)
    Just row ->
      case row.rowStatus of
        "paused" ->
          continueExisting cfg db store tenant row $ \ws hid provider ->
            resumeDriver ws hid provider
        "awaiting_confirm" ->
          pure $
            Left
              ( Conflict
                  "awaiting_confirm"
                  "run is awaiting confirm; call approve instead of resume"
              )
        other ->
          pure $
            Left
              ( Conflict
                  "conflict"
                  ("cannot resume run in status " <> other)
              )

approveRun ::
  Config ->
  Db ->
  BlobStore ->
  TenantId ->
  UUID ->
  ApproveRequest ->
  Text ->
  IO (Either RunError RunResponse)
approveRun cfg db store tenant runId req actorLabel = do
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
              continueExisting cfg db store tenant row $ \ws hid' provider ->
                approveDriver ws hid' req.arYes provider
        other ->
          pure $
            Left
              ( Conflict
                  "conflict"
                  ("cannot approve run in status " <> other)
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
  TenantId ->
  CreateRunRequest ->
  StepMode ->
  LlmProvider ->
  [(Ident, Value)] ->
  IO (Either RunError RunResponse)
startFresh cfg db store tenant req mode provider inputs = do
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
                      executeStart
                        cfg
                        db
                        store
                        tenant
                        row
                        rev
                        tipInfo
                        provider
                        inputs
                        mode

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
  TenantId ->
  RunRow ->
  RevisionInfo ->
  Maybe TipInfo ->
  LlmProvider ->
  [(Ident, Value)] ->
  StepMode ->
  IO (Either RunError RunResponse)
executeStart cfg db store tenant row rev tipInfo provider inputs mode = do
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
  let hwflRunId = fromMaybe ("run-" <> T.pack (show row.rowId)) row.rowHwflRunId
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
      row.rowSkipCheck
      row.rowCostEnabled
      mode
      (Just hwflRunId)
  case result of
    Left err -> finalizeDriverError db store tenant row warm err
    Right outcome -> finalizeOutcome db store tenant row warm outcome

continueExisting ::
  Config ->
  Db ->
  BlobStore ->
  TenantId ->
  RunRow ->
  (FilePath -> Text -> LlmProvider -> IO RunOutcome) ->
  IO (Either RunError RunResponse)
continueExisting cfg db store tenant row drive = do
  case resolveProvider row.rowProviderName of
    Left msg -> pure (Left (ValidationError "unsupported_provider" msg))
    Right provider ->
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
                  outcome <- drive warm.wsWorkspaceDir hid provider
                  finalizeOutcome db store tenant row warm outcome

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
  _ <- checkpointArtifacts store warm row
  tearDownSandbox warm.wsRoot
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
          Just (object ["error" .= message]),
          Nothing :: Maybe Text,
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
      (confirmTitle, confirmDetail) = outcomeConfirm outcome
      summary = outcomeSummary outcome
      hwflRunId = outcomeHwflRunId outcome
      mErr = outcomeError outcome
      (errCode, errMsg) = case mErr of
        Just (c, m) -> (Just c, Just m)
        Nothing -> (Nothing, Nothing)
      terminal = status `elem` ["completed", "failed", "cancelled"]
  _ <- checkpointArtifacts store warm row {rowHwflRunId = Just hwflRunId}
  if terminal
    then tearDownSandbox warm.wsRoot
    else pure ()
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
          summary,
          if terminal then Nothing else Just (T.pack warm.wsRoot),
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

-- | Best-effort: store snapshot.json / spans.jsonl when present.
checkpointArtifacts :: BlobStore -> WarmSandbox -> RunRow -> IO ()
checkpointArtifacts store warm row = do
  case row.rowHwflRunId of
    Nothing -> pure ()
    Just hid -> do
      let runDir =
            warm.wsWorkspaceDir </> ".hwfl" </> "runs" </> T.unpack hid
          snapPath = runDir </> "snapshot.json"
          spansPath = runDir </> "spans.jsonl"
      snapExists <- doesFileExist snapPath
      spansExists <- doesFileExist spansPath
      _ <-
        if snapExists
          then Just <$> (BS.readFile snapPath >>= store.bsPut)
          else pure Nothing
      _ <-
        if spansExists
          then Just <$> (BS.readFile spansPath >>= store.bsPut)
          else pure Nothing
      pure ()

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
    <*> D.column (D.nullable D.jsonb)
    <*> D.column (D.nullable D.text)
    <*> D.column (D.nullable D.timestamptz)
    <*> D.column (D.nullable D.timestamptz)
    <*> D.column (D.nonNullable D.timestamptz)
    <*> D.column (D.nonNullable D.timestamptz)

runSelectCols :: Text
runSelectCols =
  "id, workflow_id, workflow_revision_id, workspace_id, workspace_tip_id, \
  \hwfl_run_id, status, inputs, provider_name, mode, skip_check, cost_enabled, \
  \client_request_id, error_code, error_message, confirm_title, confirm_detail, \
  \outcome_summary, sandbox_path, started_at, finished_at, created_at, updated_at"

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
      \  outcome_summary = $8, \
      \  sandbox_path = $9, \
      \  finished_at = CASE WHEN $10 THEN now() ELSE finished_at END, \
      \  updated_at = now() \
      \WHERE tenant_id = $1 AND id = $2 \
      \RETURNING "
        <> runSelectCols
    )
    ( ((\(a, _, _, _, _, _, _, _, _, _) -> a) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, b, _, _, _, _, _, _, _, _) -> b) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, _, c, _, _, _, _, _, _, _) -> c) >$< E.param (E.nonNullable E.text))
        <> ((\(_, _, _, d, _, _, _, _, _, _) -> d) >$< E.param (E.nullable E.text))
        <> ((\(_, _, _, _, e, _, _, _, _, _) -> e) >$< E.param (E.nullable E.text))
        <> ((\(_, _, _, _, _, f, _, _, _, _) -> f) >$< E.param (E.nullable E.text))
        <> ((\(_, _, _, _, _, _, g, _, _, _) -> g) >$< E.param (E.nullable E.text))
        <> ((\(_, _, _, _, _, _, _, h, _, _) -> h) >$< E.param (E.nullable E.jsonb))
        <> ((\(_, _, _, _, _, _, _, _, i, _) -> i) >$< E.param (E.nullable E.text))
        <> ((\(_, _, _, _, _, _, _, _, _, j) -> j) >$< E.param (E.nonNullable E.bool))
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
