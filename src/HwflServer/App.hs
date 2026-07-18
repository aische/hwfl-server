-- | Application wiring: config, DB, BlobStore, worker, Warp + SSE.
module HwflServer.App
  ( runApp,
  )
where

import Control.Concurrent.STM (atomically, readTChan)
import Control.Exception (bracket)
import Data.Aeson (encode, object, (.=))
import Data.ByteString.Builder (lazyByteString)
import Data.String (fromString)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Time (getCurrentTime)
import Data.UUID qualified as UUID
import HwflServer.Api (Env (..), app)
import HwflServer.Auth (AuthError (..), requireBearer)
import HwflServer.BlobStore (newFsBlobStore)
import HwflServer.Config (Config (..), loadConfig)
import HwflServer.Db
  ( closeDb,
    connectDb,
    defaultTenantId,
    ensureSchema,
  )
import HwflServer.Hwfl.ObserverBus
  ( LiveEvent (..),
    formatSseFrame,
    heartbeatFrame,
    newObserverBus,
    subscribe,
  )
import HwflServer.Runs qualified as Runs
import HwflServer.Worker (startBackgroundLoops)
import Network.HTTP.Types
  ( hAuthorization,
    hContentType,
    status200,
    status401,
    status404,
  )
import Network.Wai
  ( Application,
    Request,
    Response,
    ResponseReceived,
    pathInfo,
    requestHeaders,
    responseLBS,
    responseStream,
  )
import Network.Wai.Handler.Warp
  ( defaultSettings,
    runSettings,
    setHost,
    setPort,
  )
import System.Directory (createDirectoryIfMissing)
import System.FilePath ((</>))
import System.IO (hFlush, stdout)
import System.Timeout (timeout)
import Text.Printf (printf)

runApp :: IO ()
runApp = do
  cfg <- loadConfig
  prepareDataRoot cfg.cfgDataRoot
  bracket (connectDb cfg.cfgDatabaseUrl) closeDb $ \db -> do
    ensureSchema db cfg.cfgSchemaPath
    tenantId <- defaultTenantId db
    blobStore <- newFsBlobStore (cfg.cfgDataRoot </> "blobs")
    bus <- newObserverBus
    let env =
          Env
            { envConfig = cfg,
              envDb = db,
              envBlobStore = blobStore,
              envTenantId = tenantId,
              envObserverBus = bus
            }
        settings =
          setPort cfg.cfgBindPort $
            setHost (fromString cfg.cfgBindHost) defaultSettings
    startBackgroundLoops cfg db blobStore bus tenantId
    printf "hwfl-server listening on %s:%d\n" cfg.cfgBindHost cfg.cfgBindPort
    hFlush stdout
    runSettings settings (appWithSse env)

appWithSse :: Env -> Application
appWithSse env req respond = do
  mSse <- tryHandleSse env req respond
  case mSse of
    Just received -> pure received
    Nothing -> servantApp env req respond
  where
    servantApp = app

tryHandleSse :: Env -> Request -> (Response -> IO ResponseReceived) -> IO (Maybe ResponseReceived)
tryHandleSse env req respond =
  case filter (not . T.null) (pathInfo req) of
    ["api", "v1", "runs", runIdText, "events"] ->
      Just <$> handleSse env runIdText req respond
    _ -> pure Nothing

handleSse ::
  Env ->
  Text ->
  Request ->
  (Response -> IO ResponseReceived) ->
  IO ResponseReceived
handleSse env runIdText req respond =
  case UUID.fromString (T.unpack runIdText) of
    Nothing -> respond notFoundJson
    Just runId -> do
      let mAuth = lookup hAuthorization (requestHeaders req)
          authHeader = fmap TE.decodeUtf8 mAuth
      case requireBearer env.envConfig.cfgAuthToken authHeader of
        Left AuthMissing -> respond unauthorizedJson
        Left AuthInvalid -> respond unauthorizedJson
        Right () -> do
          mRun <- Runs.getRun env.envDb env.envTenantId runId
          case mRun of
            Left _ -> respond notFoundJson
            Right run -> do
              chan <- subscribe env.envObserverBus runId
              let hwflRunId = maybe "" id run.rrHwflRunId
                  heartbeatUs = env.envConfig.cfgSseHeartbeatSec * 1000000
              respond $
                responseStream
                  status200
                  [ (hContentType, "text/event-stream"),
                    ("Cache-Control", "no-cache"),
                    ("Connection", "keep-alive")
                  ]
                  ( \write flush -> do
                      let go = do
                            mEv <- timeout heartbeatUs (atomically (readTChan chan))
                            case mEv of
                              Nothing -> do
                                at <- getCurrentTime
                                write (lazyByteString (heartbeatFrame at runId hwflRunId))
                                flush
                                go
                              Just ev -> do
                                write (lazyByteString (formatSseFrame ev))
                                flush
                                if ev.leType == "finished"
                                  then pure ()
                                  else go
                      go
                  )

notFoundJson :: Response
notFoundJson =
  responseLBS
    status404
    [(hContentType, "application/json")]
    (encode (object ["ok" .= False, "error" .= object ["code" .= ("not_found" :: Text)]]))

unauthorizedJson :: Response
unauthorizedJson =
  responseLBS
    status401
    [(hContentType, "application/json")]
    ( encode
        ( object
            [ "ok" .= False,
              "error"
                .= object
                  [ "code" .= ("unauthorized" :: Text),
                    "message" .= ("invalid or missing bearer token" :: Text)
                  ]
            ]
        )
    )

prepareDataRoot :: FilePath -> IO ()
prepareDataRoot root = do
  createDirectoryIfMissing True root
  createDirectoryIfMissing True (root </> "blobs")
  createDirectoryIfMissing True (root </> "sandboxes")
  createDirectoryIfMissing True (root </> "scratch")
