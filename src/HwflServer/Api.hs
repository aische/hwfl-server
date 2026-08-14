-- | Servant HTTP surface.
module HwflServer.Api
  ( Api,
    api,
    Env (..),
    server,
    app,
  )
where

import Control.Monad.IO.Class (liftIO)
import Data.Aeson (FromJSON (..), ToJSON (..), encode, object, withObject, (.:), (.=))
import Data.Aeson qualified as Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.ByteString (ByteString)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.UUID (UUID)
import HwflServer.Auth (AuthError (..), requireBearer)
import HwflServer.BlobStore (BlobStore)
import HwflServer.Config (Config (..))
import HwflServer.Db (Db, TenantId, pingDb)
import HwflServer.Hwfl.Bridge
  ( CheckErrorBody (..),
    CheckResult (..),
    checkProjectPath,
  )
import HwflServer.Hwfl.ObserverBus (ObserverBus)
import HwflServer.Jobs (AsyncEnqueueResponse)
import HwflServer.Runs
  ( ApproveRequest (..),
    ChooseRequest (..),
    CreateRunRequest (..),
    CreateRunResult (..),
    ExtendRequest (..),
    ReplyRequest (..),
    RunError,
    RunResponse,
  )
import HwflServer.Runs qualified as Runs
import HwflServer.Sandbox (materializeFixture)
import HwflServer.Workflows
  ( CreateRevisionRequest (..),
    CreateWorkflowRequest,
    RevisionFilesResponse,
    SoftDeleteResponse,
    WorkflowDetail,
    WorkflowError (..),
    WorkflowSummary,
    RevisionResponse,
    checkRevision,
    createRevision,
    createRevisionFromArchive,
    createWorkflow,
    getRevision,
    getWorkflow,
    listRevisionFiles,
    listRevisions,
    listWorkflows,
    readRevisionFile,
    softDeleteWorkflow,
  )
import HwflServer.Workspaces
  ( CreateWorkspaceRequest,
    TipFilesResponse,
    TipResponse,
    WorkspaceDetail,
    WorkspaceSummary,
  )
import HwflServer.Workspaces qualified as Workspaces
import Servant
import System.Directory (doesDirectoryExist, getPermissions, writable)
import System.FilePath ((</>))

data Env = Env
  { envConfig :: Config,
    envDb :: Db,
    envBlobStore :: BlobStore,
    envTenantId :: TenantId,
    envObserverBus :: ObserverBus
  }

newtype HealthResponse = HealthResponse
  { hrStatus :: Text
  }
  deriving stock (Eq, Show)

instance ToJSON HealthResponse where
  toJSON r = object ["status" .= r.hrStatus]

data ReadyResponse = ReadyResponse
  { rrStatus :: Text,
    rrDatabase :: Bool,
    rrDataRootWritable :: Bool
  }
  deriving stock (Eq, Show)

instance ToJSON ReadyResponse where
  toJSON r =
    object
      [ "status" .= r.rrStatus,
        "database" .= r.rrDatabase,
        "data_root_writable" .= r.rrDataRootWritable
      ]

newtype CheckRequest = CheckRequest
  { cqFixtureKey :: Text
  }
  deriving stock (Eq, Show)

instance FromJSON CheckRequest where
  parseJSON = withObject "CheckRequest" $ \o ->
    CheckRequest <$> o .: "fixture_key"

data ErrorBody = ErrorBody
  { ebCode :: Text,
    ebMessage :: Text
  }
  deriving stock (Eq, Show)

instance ToJSON ErrorBody where
  toJSON e = object ["code" .= e.ebCode, "message" .= e.ebMessage]

data ErrorResponse = ErrorResponse
  { erOk :: Bool,
    erError :: ErrorBody
  }
  deriving stock (Eq, Show)

instance ToJSON ErrorResponse where
  toJSON r = object ["ok" .= r.erOk, "error" .= r.erError]

type AuthHeader = Header "Authorization" Text

type HealthApi = "health" :> Get '[JSON] HealthResponse

type ReadyApi = "ready" :> Get '[JSON] ReadyResponse

type CheckApi =
  "api"
    :> "v1"
    :> "check"
    :> AuthHeader
    :> ReqBody '[JSON] CheckRequest
    :> Post '[JSON] CheckResult

type WorkflowsApi =
  "api"
    :> "v1"
    :> "workflows"
    :> AuthHeader
    :> ( ReqBody '[JSON] CreateWorkflowRequest :> Post '[JSON] WorkflowSummary
           :<|> Get '[JSON] [WorkflowSummary]
           :<|> Capture "workflow_id" UUID
             :> ( Get '[JSON] WorkflowDetail
                    :<|> Delete '[JSON] SoftDeleteResponse
                    :<|> "revisions"
                      :> ( ReqBody '[JSON] CreateRevisionRequest :> Post '[JSON] RevisionResponse
                             :<|> ReqBody '[OctetStream] ByteString :> Post '[JSON] RevisionResponse
                             :<|> Get '[JSON] [RevisionResponse]
                             :<|> Capture "revision_id" UUID
                               :> ( Get '[JSON] RevisionResponse
                                      :<|> "check" :> Post '[JSON] CheckResult
                                      :<|> "files"
                                        :> ( Get '[JSON] RevisionFilesResponse
                                               :<|> CaptureAll "path" Text :> Get '[OctetStream] ByteString
                                           )
                                  )
                         )
                )
       )

type WorkspacesApi =
  "api"
    :> "v1"
    :> "workspaces"
    :> AuthHeader
    :> ( ReqBody '[JSON] CreateWorkspaceRequest :> Post '[JSON] WorkspaceDetail
           :<|> Get '[JSON] [WorkspaceSummary]
           :<|> Capture "workspace_id" UUID
             :> ( Get '[JSON] WorkspaceDetail
                    :<|> Delete '[JSON] Workspaces.SoftDeleteResponse
                    :<|> "tips"
                      :> ( ReqBody '[OctetStream] ByteString :> Post '[JSON] TipResponse
                             :<|> Capture "tip_id" UUID
                               :> ( Get '[JSON] TipResponse
                                      :<|> "files"
                                        :> ( Get '[JSON] TipFilesResponse
                                               :<|> CaptureAll "path" Text :> Get '[OctetStream] ByteString
                                           )
                                  )
                         )
                    :<|> "download" :> Get '[OctetStream] ByteString
                )
       )

type RunsApi =
  "api"
    :> "v1"
    :> "runs"
    :> AuthHeader
    :> ( ReqBody '[JSON] CreateRunRequest :> Post '[JSON] RunResponse
           :<|> Get '[JSON] [RunResponse]
           :<|> Capture "run_id" UUID
             :> ( Get '[JSON] RunResponse
                    :<|> "step" :> Post '[JSON] RunResponse
                    :<|> "resume" :> Post '[JSON] RunResponse
                    :<|> "approve" :> ReqBody '[JSON] ApproveRequest :> Post '[JSON] RunResponse
                    :<|> "choose" :> ReqBody '[JSON] ChooseRequest :> Post '[JSON] RunResponse
                    :<|> "reply" :> ReqBody '[JSON] ReplyRequest :> Post '[JSON] RunResponse
                    :<|> "extend" :> ReqBody '[JSON] ExtendRequest :> Post '[JSON] RunResponse
                    :<|> "meta" :> Get '[JSON] Aeson.Value
                    :<|> "spans"
                      :> QueryParam "name_prefix" Text
                      :> QueryParam "kind" Text
                      :> QueryParam "limit" Int
                      :> Get '[JSON] Aeson.Value
                    :<|> "snapshot" :> Get '[JSON] Aeson.Value
                    :<|> "show"
                      :> QueryParam "mode" Text
                      :> QueryParam "filter" Text
                      :> Get '[PlainText] Text
                    :<|> "workspace" :> Get '[OctetStream] ByteString
                )
       )

type Api = HealthApi :<|> ReadyApi :<|> CheckApi :<|> WorkflowsApi :<|> WorkspacesApi :<|> RunsApi

api :: Proxy Api
api = Proxy

server :: Env -> Server Api
server env =
  health
    :<|> ready env
    :<|> checkFixture env
    :<|> workflowsServer env
    :<|> workspacesServer env
    :<|> runsServer env

app :: Env -> Application
app env = serve api (server env)

health :: Handler HealthResponse
health = pure (HealthResponse "ok")

ready :: Env -> Handler ReadyResponse
ready env = liftIO $ do
  dbOk <- pingDb env.envDb
  rootOk <- isWritableDir env.envConfig.cfgDataRoot
  let ok = dbOk && rootOk
  pure
    ReadyResponse
      { rrStatus = if ok then "ready" else "not_ready",
        rrDatabase = dbOk,
        rrDataRootWritable = rootOk
      }

checkFixture :: Env -> Maybe Text -> CheckRequest -> Handler CheckResult
checkFixture env authHeader req = do
  requireAuth env authHeader
  liftIO $ do
    let fixtureDir =
          env.envConfig.cfgFixturesDir </> T.unpack req.cqFixtureKey
    exists <- doesDirectoryExist fixtureDir
    if not exists
      then
        pure $
          CheckFailed
            CheckErrorBody
              { ceCode = "not_found",
                ceMessage = "unknown fixture: " <> req.cqFixtureKey
              }
      else do
        (_blobId, projectDir) <-
          materializeFixture
            env.envConfig.cfgDataRoot
            env.envBlobStore
            env.envTenantId
            fixtureDir
        checkProjectPath projectDir

workflowsServer :: Env -> Maybe Text -> Server WorkflowsApi'sTail
workflowsServer env authHeader =
  createWorkflowH
    :<|> listWorkflowsH
    :<|> workflowById
  where
    -- Type synonym for the tail after AuthHeader is consumed is awkward;
    -- keep handlers inline.
    createWorkflowH req = do
      requireAuth env authHeader
      result <- liftIO $ createWorkflow env.envDb env.envTenantId req
      case result of
        Left err -> throwWorkflowError err
        Right w -> pure w

    listWorkflowsH = do
      requireAuth env authHeader
      liftIO $ listWorkflows env.envDb env.envTenantId

    workflowById workflowId =
      getWorkflowH
        :<|> deleteWorkflowH
        :<|> revisionsH
      where
        getWorkflowH = do
          requireAuth env authHeader
          result <- liftIO $ getWorkflow env.envDb env.envTenantId workflowId
          case result of
            Left err -> throwWorkflowError err
            Right w -> pure w

        deleteWorkflowH = do
          requireAuth env authHeader
          result <- liftIO $ softDeleteWorkflow env.envDb env.envTenantId workflowId
          case result of
            Left err -> throwWorkflowError err
            Right r -> pure r

        revisionsH =
          createRevJsonH
            :<|> createRevUploadH
            :<|> listRevsH
            :<|> revisionById
          where
            createRevJsonH req = do
              requireAuth env authHeader
              result <-
                liftIO $
                  createRevision
                    env.envConfig
                    env.envDb
                    env.envBlobStore
                    env.envTenantId
                    workflowId
                    req
              case result of
                Left err -> throwWorkflowError err
                Right r -> pure r

            createRevUploadH archive = do
              requireAuth env authHeader
              result <-
                liftIO $
                  createRevisionFromArchive
                    env.envDb
                    env.envBlobStore
                    env.envTenantId
                    workflowId
                    Nothing
                    archive
              case result of
                Left err -> throwWorkflowError err
                Right r -> pure r

            listRevsH = do
              requireAuth env authHeader
              result <- liftIO $ listRevisions env.envDb env.envTenantId workflowId
              case result of
                Left err -> throwWorkflowError err
                Right rs -> pure rs

            revisionById revisionId =
              getRevH
                :<|> checkRevH
                :<|> revFilesH
              where
                getRevH = do
                  requireAuth env authHeader
                  result <-
                    liftIO $
                      getRevision env.envDb env.envTenantId workflowId revisionId
                  case result of
                    Left err -> throwWorkflowError err
                    Right r -> pure r

                checkRevH = do
                  requireAuth env authHeader
                  result <-
                    liftIO $
                      checkRevision
                        env.envConfig
                        env.envDb
                        env.envBlobStore
                        env.envTenantId
                        workflowId
                        revisionId
                  case result of
                    Left err -> throwWorkflowError err
                    Right r -> pure r

                revFilesH =
                  listRevFilesH
                    :<|> readRevFileH
                  where
                    listRevFilesH = do
                      requireAuth env authHeader
                      result <-
                        liftIO $
                          listRevisionFiles
                            env.envDb
                            env.envBlobStore
                            env.envTenantId
                            workflowId
                            revisionId
                      case result of
                        Left err -> throwWorkflowError err
                        Right files -> pure files

                    readRevFileH pathSegments = do
                      requireAuth env authHeader
                      result <-
                        liftIO $
                          readRevisionFile
                            env.envDb
                            env.envBlobStore
                            env.envTenantId
                            workflowId
                            revisionId
                            pathSegments
                      case result of
                        Left err -> throwWorkflowError err
                        Right bytes -> pure bytes

-- Placeholder to document the AuthHeader-stripped workflows API shape.
type WorkflowsApi'sTail =
  ReqBody '[JSON] CreateWorkflowRequest :> Post '[JSON] WorkflowSummary
    :<|> Get '[JSON] [WorkflowSummary]
    :<|> Capture "workflow_id" UUID
      :> ( Get '[JSON] WorkflowDetail
             :<|> Delete '[JSON] SoftDeleteResponse
             :<|> "revisions"
               :> ( ReqBody '[JSON] CreateRevisionRequest :> Post '[JSON] RevisionResponse
                      :<|> ReqBody '[OctetStream] ByteString :> Post '[JSON] RevisionResponse
                      :<|> Get '[JSON] [RevisionResponse]
                      :<|> Capture "revision_id" UUID
                        :> ( Get '[JSON] RevisionResponse
                               :<|> "check" :> Post '[JSON] CheckResult
                               :<|> "files"
                                 :> ( Get '[JSON] RevisionFilesResponse
                                        :<|> CaptureAll "path" Text :> Get '[OctetStream] ByteString
                                    )
                           )
                  )
         )

requireAuth :: Env -> Maybe Text -> Handler ()
requireAuth env authHeader =
  case requireBearer env.envConfig.cfgAuthToken authHeader of
    Left AuthMissing ->
      throwJsonError err401 "unauthorized" "missing Authorization bearer token"
    Left AuthInvalid ->
      throwJsonError err401 "unauthorized" "invalid bearer token"
    Right () -> pure ()

workspacesServer :: Env -> Maybe Text -> Server WorkspacesApi'sTail
workspacesServer env authHeader =
  createWorkspaceH
    :<|> listWorkspacesH
    :<|> workspaceById
  where
    createWorkspaceH req = do
      requireAuth env authHeader
      result <-
        liftIO $
          Workspaces.createWorkspace env.envDb env.envTenantId req
      case result of
        Left err -> throwWorkspaceError err
        Right w -> pure w

    listWorkspacesH = do
      requireAuth env authHeader
      liftIO $ Workspaces.listWorkspaces env.envDb env.envTenantId

    workspaceById workspaceId =
      getWorkspaceH
        :<|> deleteWorkspaceH
        :<|> tipsH
        :<|> downloadH
      where
        getWorkspaceH = do
          requireAuth env authHeader
          result <-
            liftIO $
              Workspaces.getWorkspace env.envDb env.envTenantId workspaceId
          case result of
            Left err -> throwWorkspaceError err
            Right w -> pure w

        deleteWorkspaceH = do
          requireAuth env authHeader
          result <-
            liftIO $
              Workspaces.softDeleteWorkspace env.envDb env.envTenantId workspaceId
          case result of
            Left err -> throwWorkspaceError err
            Right r -> pure r

        tipsH =
          createTipH
            :<|> tipById
          where
            createTipH archive = do
              requireAuth env authHeader
              result <-
                liftIO $
                  Workspaces.createTipFromArchive
                    env.envDb
                    env.envBlobStore
                    env.envTenantId
                    workspaceId
                    archive
              case result of
                Left err -> throwWorkspaceError err
                Right tip -> pure tip

            tipById tipId =
              getTipH
                :<|> tipFilesH
              where
                getTipH = do
                  requireAuth env authHeader
                  result <-
                    liftIO $
                      Workspaces.getTip env.envDb env.envTenantId workspaceId tipId
                  case result of
                    Left err -> throwWorkspaceError err
                    Right tip -> pure tip

                tipFilesH =
                  listTipFilesH
                    :<|> readTipFileH
                  where
                    listTipFilesH = do
                      requireAuth env authHeader
                      result <-
                        liftIO $
                          Workspaces.listTipFiles
                            env.envDb
                            env.envBlobStore
                            env.envTenantId
                            workspaceId
                            tipId
                      case result of
                        Left err -> throwWorkspaceError err
                        Right files -> pure files

                    readTipFileH pathSegments = do
                      requireAuth env authHeader
                      result <-
                        liftIO $
                          Workspaces.readTipFile
                            env.envDb
                            env.envBlobStore
                            env.envTenantId
                            workspaceId
                            tipId
                            pathSegments
                      case result of
                        Left err -> throwWorkspaceError err
                        Right bytes -> pure bytes

        downloadH = do
          requireAuth env authHeader
          result <-
            liftIO $
              Workspaces.downloadCurrentTip
                env.envDb
                env.envBlobStore
                env.envTenantId
                workspaceId
          case result of
            Left err -> throwWorkspaceError err
            Right bytes -> pure bytes

type WorkspacesApi'sTail =
  ReqBody '[JSON] CreateWorkspaceRequest :> Post '[JSON] WorkspaceDetail
    :<|> Get '[JSON] [WorkspaceSummary]
    :<|> Capture "workspace_id" UUID
      :> ( Get '[JSON] WorkspaceDetail
             :<|> Delete '[JSON] Workspaces.SoftDeleteResponse
             :<|> "tips"
               :> ( ReqBody '[OctetStream] ByteString :> Post '[JSON] TipResponse
                      :<|> Capture "tip_id" UUID
                        :> ( Get '[JSON] TipResponse
                               :<|> "files"
                                 :> ( Get '[JSON] TipFilesResponse
                                        :<|> CaptureAll "path" Text :> Get '[OctetStream] ByteString
                                    )
                           )
                  )
             :<|> "download" :> Get '[OctetStream] ByteString
         )

runsServer :: Env -> Maybe Text -> Server RunsApi'sTail
runsServer env authHeader =
  createRunH
    :<|> listRunsH
    :<|> runById
  where
    createRunH req = do
      requireAuth env authHeader
      result <-
        liftIO $
          Runs.createAndStartRun
            env.envConfig
            env.envDb
            env.envBlobStore
            env.envObserverBus
            env.envTenantId
            req
      case result of
        Left err -> throwRunError err
        Right (CreateRunAsync asyncResp) -> throwAsyncAccepted asyncResp
        Right (CreateRunSync r) -> respondRun r

    listRunsH = do
      requireAuth env authHeader
      liftIO $ Runs.listRuns env.envDb env.envTenantId

    runById runId =
      getRunH
        :<|> stepH
        :<|> resumeH
        :<|> approveH
        :<|> chooseH
        :<|> replyH
        :<|> extendH
        :<|> metaH
        :<|> spansH
        :<|> snapshotH
        :<|> showH
        :<|> workspaceH
      where
        getRunH = do
          requireAuth env authHeader
          result <- liftIO $ Runs.getRun env.envDb env.envTenantId runId
          case result of
            Left err -> throwRunError err
            Right r -> pure r

        stepH = do
          requireAuth env authHeader
          result <-
            liftIO $
              Runs.stepRun
                env.envConfig
                env.envDb
                env.envBlobStore
                env.envObserverBus
                env.envTenantId
                runId
          case result of
            Left err -> throwRunError err
            Right r -> respondRun r

        resumeH = do
          requireAuth env authHeader
          result <-
            liftIO $
              Runs.resumeRun
                env.envConfig
                env.envDb
                env.envBlobStore
                env.envObserverBus
                env.envTenantId
                runId
          case result of
            Left err -> throwRunError err
            Right r -> respondRun r

        approveH req = do
          requireAuth env authHeader
          result <-
            liftIO $
              Runs.approveRun
                env.envConfig
                env.envDb
                env.envBlobStore
                env.envObserverBus
                env.envTenantId
                runId
                req
                "bearer:default"
          case result of
            Left err -> throwRunError err
            Right r -> respondRun r

        chooseH req = do
          requireAuth env authHeader
          result <-
            liftIO $
              Runs.chooseRun
                env.envConfig
                env.envDb
                env.envBlobStore
                env.envObserverBus
                env.envTenantId
                runId
                req
          case result of
            Left err -> throwRunError err
            Right r -> respondRun r

        replyH req = do
          requireAuth env authHeader
          result <-
            liftIO $
              Runs.replyRun
                env.envConfig
                env.envDb
                env.envBlobStore
                env.envObserverBus
                env.envTenantId
                runId
                req
          case result of
            Left err -> throwRunError err
            Right r -> respondRun r

        extendH req = do
          requireAuth env authHeader
          result <-
            liftIO $
              Runs.extendRun
                env.envConfig
                env.envDb
                env.envBlobStore
                env.envObserverBus
                env.envTenantId
                runId
                req
          case result of
            Left err -> throwRunError err
            Right r -> respondRun r

        metaH = do
          requireAuth env authHeader
          result <-
            liftIO $
              Runs.getRunMeta
                env.envConfig
                env.envDb
                env.envBlobStore
                env.envTenantId
                runId
          case result of
            Left err -> throwRunError err
            Right v -> pure v

        spansH namePrefix kind limit = do
          requireAuth env authHeader
          result <-
            liftIO $
              Runs.getRunSpans
                env.envConfig
                env.envDb
                env.envBlobStore
                env.envTenantId
                runId
                namePrefix
                kind
                limit
          case result of
            Left err -> throwRunError err
            Right v -> pure v

        snapshotH = do
          requireAuth env authHeader
          result <-
            liftIO $
              Runs.getRunSnapshot
                env.envConfig
                env.envDb
                env.envBlobStore
                env.envTenantId
                runId
          case result of
            Left err -> throwRunError err
            Right v -> pure v

        showH mode filt = do
          requireAuth env authHeader
          result <-
            liftIO $
              Runs.getRunShow
                env.envConfig
                env.envDb
                env.envBlobStore
                env.envTenantId
                runId
                mode
                filt
          case result of
            Left err -> throwRunError err
            Right text -> pure text

        workspaceH = do
          requireAuth env authHeader
          result <-
            liftIO $
              Runs.getRunWorkspaceArchive
                env.envDb
                env.envTenantId
                runId
          case result of
            Left err -> throwRunError err
            Right bytes -> pure bytes

type RunsApi'sTail =
  ReqBody '[JSON] CreateRunRequest :> Post '[JSON] RunResponse
    :<|> Get '[JSON] [RunResponse]
    :<|> Capture "run_id" UUID
      :> ( Get '[JSON] RunResponse
             :<|> "step" :> Post '[JSON] RunResponse
             :<|> "resume" :> Post '[JSON] RunResponse
             :<|> "approve" :> ReqBody '[JSON] ApproveRequest :> Post '[JSON] RunResponse
             :<|> "choose" :> ReqBody '[JSON] ChooseRequest :> Post '[JSON] RunResponse
             :<|> "reply" :> ReqBody '[JSON] ReplyRequest :> Post '[JSON] RunResponse
             :<|> "extend" :> ReqBody '[JSON] ExtendRequest :> Post '[JSON] RunResponse
             :<|> "meta" :> Get '[JSON] Aeson.Value
             :<|> "spans"
               :> QueryParam "name_prefix" Text
               :> QueryParam "kind" Text
               :> QueryParam "limit" Int
               :> Get '[JSON] Aeson.Value
             :<|> "snapshot" :> Get '[JSON] Aeson.Value
             :<|> "show"
               :> QueryParam "mode" Text
               :> QueryParam "filter" Text
               :> Get '[PlainText] Text
             :<|> "workspace" :> Get '[OctetStream] ByteString
         )

respondRun :: RunResponse -> Handler RunResponse
respondRun r =
  case r.rrStatus of
    "awaiting_confirm" -> throwPauseResponse r "awaiting_confirm"
    "awaiting_choice" -> throwPauseResponse r "awaiting_choice"
    "awaiting_input" -> throwPauseResponse r "awaiting_input"
    "awaiting_extend" -> throwPauseResponse r "awaiting_extend"
    "paused" -> throwPauseResponse r "paused"
    _ -> pure r

throwAsyncAccepted :: AsyncEnqueueResponse -> Handler a
throwAsyncAccepted r =
  throwError
    ServerError
      { errHTTPCode = 202,
        errReasonPhrase = "Accepted",
        errBody = encode r,
        errHeaders = [("Content-Type", "application/json")]
      }

throwPauseResponse :: RunResponse -> Text -> Handler a
throwPauseResponse r code =
  throwError
    ServerError
      { errHTTPCode = 202,
        errReasonPhrase = "Accepted",
        errBody =
          encode
            PauseResponse
              { prOk = False,
                prError =
                  PauseError
                    { peCode = code,
                      peMessage = pauseMessage r code,
                      peRunId = show r.rrId,
                      peConfirm = pauseConfirm r code,
                      peChoice = pauseChoice r code,
                      peAsk = pauseAsk r code,
                      peExtend = pauseExtend r code
                    },
                prRun = r
              },
        errHeaders = [("Content-Type", "application/json")]
      }

pauseMessage :: RunResponse -> Text -> Text
pauseMessage r code =
  case code of
    "awaiting_confirm" ->
      case r.rrConfirmTitle of
        Just title -> "awaiting confirm: " <> title
        Nothing -> fromMaybe code r.rrErrorMessage
    "awaiting_choice" ->
      case r.rrConfirmTitle of
        Just title -> "awaiting choice: " <> title
        Nothing -> fromMaybe code r.rrErrorMessage
    "awaiting_input" ->
      case r.rrConfirmTitle of
        Just prompt -> "awaiting input: " <> prompt
        Nothing -> fromMaybe code r.rrErrorMessage
    "awaiting_extend" ->
      case r.rrConfirmTitle of
        Just title -> "awaiting extend: " <> title
        Nothing -> fromMaybe code r.rrErrorMessage
    _ ->
      case (r.rrConfirmTitle, r.rrErrorMessage) of
        (_, Just msg) -> msg
        (Just title, _) -> title
        _ -> code

pauseConfirm :: RunResponse -> Text -> Maybe ConfirmBody
pauseConfirm r = \case
  "awaiting_confirm" ->
    case (r.rrConfirmTitle, r.rrConfirmDetail) of
      (Nothing, Nothing) -> Nothing
      (title, detail) ->
        Just
          ConfirmBody
            { cbTitle = fromMaybe "" title,
              cbDetail = fromMaybe "" detail
            }
  _ -> Nothing

pauseChoice :: RunResponse -> Text -> Maybe ChoiceBody
pauseChoice r = \case
  "awaiting_choice" ->
    Just
      ChoiceBody
        { chbTitle = fromMaybe "" r.rrConfirmTitle,
          chbDetail = fromMaybe "" r.rrConfirmDetail,
          chbOptions = fromMaybe [] r.rrChoiceOptions
        }
  _ -> Nothing

pauseAsk :: RunResponse -> Text -> Maybe AskBody
pauseAsk r = \case
  "awaiting_input" ->
    Just
      AskBody
        { abPrompt = fromMaybe "" r.rrConfirmTitle,
          abDetail = fromMaybe "" r.rrConfirmDetail
        }
  _ -> Nothing

pauseExtend :: RunResponse -> Text -> Maybe ExtendBody
pauseExtend r = \case
  "awaiting_extend" ->
    Just
      ExtendBody
        { extRoundsUsed = jsonIntField "rounds_used" r.rrOutcomeSummary,
          extRoundsBudget = jsonIntField "rounds_budget" r.rrOutcomeSummary,
          extSuggestedExtra = jsonIntField "suggested_extra" r.rrOutcomeSummary
        }
  _ -> Nothing

jsonIntField :: Text -> Maybe Aeson.Value -> Int
jsonIntField name = \case
  Just (Aeson.Object o) ->
    case KM.lookup (Key.fromText name) o of
      Just (Aeson.Number n) -> round n
      _ -> 0
  _ -> 0

data ConfirmBody = ConfirmBody
  { cbTitle :: Text,
    cbDetail :: Text
  }
  deriving stock (Eq, Show)

instance ToJSON ConfirmBody where
  toJSON c = object ["title" .= c.cbTitle, "detail" .= c.cbDetail]

data ChoiceBody = ChoiceBody
  { chbTitle :: Text,
    chbDetail :: Text,
    chbOptions :: [Text]
  }
  deriving stock (Eq, Show)

instance ToJSON ChoiceBody where
  toJSON c =
    object
      [ "title" .= c.chbTitle,
        "detail" .= c.chbDetail,
        "options" .= c.chbOptions
      ]

data AskBody = AskBody
  { abPrompt :: Text,
    abDetail :: Text
  }
  deriving stock (Eq, Show)

instance ToJSON AskBody where
  toJSON a = object ["prompt" .= a.abPrompt, "detail" .= a.abDetail]

data ExtendBody = ExtendBody
  { extRoundsUsed :: Int,
    extRoundsBudget :: Int,
    extSuggestedExtra :: Int
  }
  deriving stock (Eq, Show)

instance ToJSON ExtendBody where
  toJSON e =
    object
      [ "rounds_used" .= e.extRoundsUsed,
        "rounds_budget" .= e.extRoundsBudget,
        "suggested_extra" .= e.extSuggestedExtra
      ]

data PauseError = PauseError
  { peCode :: Text,
    peMessage :: Text,
    peRunId :: String,
    peConfirm :: Maybe ConfirmBody,
    peChoice :: Maybe ChoiceBody,
    peAsk :: Maybe AskBody,
    peExtend :: Maybe ExtendBody
  }
  deriving stock (Eq, Show)

instance ToJSON PauseError where
  toJSON e =
    object $
      [ "code" .= e.peCode,
        "message" .= e.peMessage,
        "run_id" .= e.peRunId
      ]
        ++ maybe [] (\c -> ["confirm" .= c]) e.peConfirm
        ++ maybe [] (\c -> ["choice" .= c]) e.peChoice
        ++ maybe [] (\a -> ["ask" .= a]) e.peAsk
        ++ maybe [] (\x -> ["extend" .= x]) e.peExtend

data PauseResponse = PauseResponse
  { prOk :: Bool,
    prError :: PauseError,
    prRun :: RunResponse
  }
  deriving stock (Eq, Show)

instance ToJSON PauseResponse where
  toJSON r =
    object
      [ "ok" .= r.prOk,
        "error" .= r.prError,
        "run" .= r.prRun
      ]

throwWorkflowError :: WorkflowError -> Handler a
throwWorkflowError = \case
  WorkflowNotFound ->
    throwJsonError err404 "not_found" "workflow not found"
  RevisionNotFound ->
    throwJsonError err404 "not_found" "revision not found"
  RevisionFileNotFound ->
    throwJsonError err404 "not_found" "file not found in revision"
  ValidationError code message ->
    throwJsonError err400 code message

throwWorkspaceError :: Workspaces.WorkspaceError -> Handler a
throwWorkspaceError = \case
  Workspaces.WorkspaceNotFound ->
    throwJsonError err404 "not_found" "workspace not found"
  Workspaces.TipNotFound ->
    throwJsonError err404 "not_found" "workspace tip not found"
  Workspaces.TipFileNotFound ->
    throwJsonError err404 "not_found" "file not found in tip"
  Workspaces.NoCurrentTip ->
    throwJsonError err404 "no_current_tip" "workspace has no current tip"
  Workspaces.ValidationError code message ->
    throwJsonError err400 code message

throwRunError :: RunError -> Handler a
throwRunError = \case
  Runs.RunNotFound ->
    throwJsonError err404 "not_found" "run not found"
  Runs.WorkflowNotFound ->
    throwJsonError err404 "not_found" "workflow not found"
  Runs.RevisionNotFound ->
    throwJsonError err404 "not_found" "revision not found"
  Runs.WorkspaceNotFound ->
    throwJsonError err404 "not_found" "workspace not found"
  Runs.TipNotFound ->
    throwJsonError err404 "not_found" "workspace tip not found"
  Runs.ArtifactsNotFound ->
    throwJsonError err404 "not_found" "run artifacts not found"
  Runs.ValidationError code message ->
    throwJsonError err400 code message
  Runs.Conflict code message ->
    throwJsonError err409 code message
  Runs.CheckFailed message ->
    throwJsonError err422 "check_failed" message
  Runs.DriverFailed code message ->
    throwJsonError err502 code message

throwJsonError :: ServerError -> Text -> Text -> Handler a
throwJsonError base code message =
  throwError
    base
      { errBody =
          encode
            ErrorResponse
              { erOk = False,
                erError = ErrorBody code message
              },
        errHeaders = [("Content-Type", "application/json")]
      }

isWritableDir :: FilePath -> IO Bool
isWritableDir path = do
  exists <- doesDirectoryExist path
  if not exists
    then pure False
    else writable <$> getPermissions path
