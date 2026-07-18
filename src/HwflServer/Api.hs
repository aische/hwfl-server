-- | Servant HTTP surface for Phase 0.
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
import Data.Text (Text)
import Data.Text qualified as T
import HwflServer.Auth (AuthError (..), requireBearer)
import HwflServer.BlobStore (BlobStore)
import HwflServer.Config (Config (..))
import HwflServer.Db (Db, TenantId, pingDb)
import HwflServer.Hwfl.Bridge
  ( CheckErrorBody (..),
    CheckResult (..),
    checkProjectPath,
  )
import HwflServer.Sandbox (materializeFixture)
import Servant
import System.Directory (doesDirectoryExist, getPermissions, writable)
import System.FilePath ((</>))

data Env = Env
  { envConfig :: Config,
    envDb :: Db,
    envBlobStore :: BlobStore,
    envTenantId :: TenantId
  }

data HealthResponse = HealthResponse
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

data CheckRequest = CheckRequest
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

type HealthApi = "health" :> Get '[JSON] HealthResponse

type ReadyApi = "ready" :> Get '[JSON] ReadyResponse

type CheckApi =
  "api"
    :> "v1"
    :> "check"
    :> Header "Authorization" Text
    :> ReqBody '[JSON] CheckRequest
    :> Post '[JSON] CheckResult

type Api = HealthApi :<|> ReadyApi :<|> CheckApi

api :: Proxy Api
api = Proxy

server :: Env -> Server Api
server env = health :<|> ready env :<|> checkFixture env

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
checkFixture env authHeader req =
  case requireBearer env.envConfig.cfgAuthToken authHeader of
    Left AuthMissing ->
      throwJsonError err401 "unauthorized" "missing Authorization bearer token"
    Left AuthInvalid ->
      throwJsonError err401 "unauthorized" "invalid bearer token"
    Right () -> liftIO $ do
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

throwJsonError :: ServerError -> Text -> Text -> Handler a
throwJsonError base code message =
  throwError
    base
      { errBody =
          encode
            ErrorResponse
              { erOk = False,
                erError = ErrorBody code message
              }
      }

isWritableDir :: FilePath -> IO Bool
isWritableDir path = do
  exists <- doesDirectoryExist path
  if not exists
    then pure False
    else writable <$> getPermissions path
