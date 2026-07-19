-- | Environment configuration for hwfl-server.
module HwflServer.Config
  ( Config (..),
    loadConfig,
  )
where

import Configuration.Dotenv (defaultConfig, loadFile)
import Control.Exception (try)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import System.Environment (lookupEnv)
import System.FilePath ((</>))

data Config = Config
  { cfgDataRoot :: FilePath,
    cfgDatabaseUrl :: Text,
    cfgBindHost :: String,
    cfgBindPort :: Int,
    cfgAuthToken :: Text,
    cfgFixturesDir :: FilePath,
    cfgSchemaPath :: FilePath,
    -- | Absolute/relative roots allowed for @source=local_path@ revision import.
    -- Empty means local_path is disabled.
    cfgLocalImportRoots :: [FilePath],
    -- | Tear down warm sandboxes idle longer than this (paused / awaiting_confirm).
    cfgSandboxIdleTtlSec :: Int,
    -- | SSE heartbeat interval.
    cfgSseHeartbeatSec :: Int,
    -- | Worker identity for job locks.
    cfgWorkerId :: Text,
    -- | Global llm-simple model catalog. Revision-local
    -- @model-catalog.json@ overrides this when present.
    cfgModelCatalog :: FilePath,
    -- | Opt-in llm-simple request/response JSON dumps under @./dumps@
    -- (process cwd). Matches hwfl CLI @--dump@.
    cfgLlmDump :: Bool
  }
  deriving stock (Eq, Show)

-- | Load optional @.env@ then read process environment.
loadConfig :: IO Config
loadConfig = do
  _ <- try @IOError (loadFile defaultConfig)
  dataRoot <- envOr "HWFL_SERVER_DATA_ROOT" "data"
  databaseUrl <-
    envOr
      "HWFL_SERVER_DATABASE_URL"
      "postgres://hwfl:hwfl@localhost:5433/hwfl_server"
  bind <- envOr "HWFL_SERVER_BIND" "127.0.0.1:8080"
  authToken <- envOr "HWFL_SERVER_AUTH_TOKEN" "dev-token"
  fixturesDir <- envOr "HWFL_SERVER_FIXTURES_DIR" "fixtures"
  schemaPath <- envOr "HWFL_SERVER_SCHEMA_PATH" ("sql" </> "schema.sql")
  localRootsRaw <- envOr "HWFL_SERVER_LOCAL_IMPORT_ROOTS" ""
  idleTtl <- envOr "HWFL_SERVER_SANDBOX_IDLE_TTL_SEC" "300"
  heartbeat <- envOr "HWFL_SERVER_SSE_HEARTBEAT_SEC" "15"
  workerId <- envOr "HWFL_SERVER_WORKER_ID" "worker-1"
  modelCatalog <- envOr "HWFL_SERVER_MODEL_CATALOG" "model-catalog.json"
  llmDumpRaw <- envOr "HWFL_SERVER_LLM_DUMP" "false"
  let (host, port) = parseBind bind
      localRoots =
        filter (not . null) $
          map T.unpack $
            T.splitOn ":" (T.pack localRootsRaw)
  pure
    Config
      { cfgDataRoot = dataRoot,
        cfgDatabaseUrl = T.pack databaseUrl,
        cfgBindHost = host,
        cfgBindPort = port,
        cfgAuthToken = T.pack authToken,
        cfgFixturesDir = fixturesDir,
        cfgSchemaPath = schemaPath,
        cfgLocalImportRoots = localRoots,
        cfgSandboxIdleTtlSec = readIntOr idleTtl 300,
        cfgSseHeartbeatSec = readIntOr heartbeat 15,
        cfgWorkerId = T.pack workerId,
        cfgModelCatalog = modelCatalog,
        cfgLlmDump = parseBoolOr llmDumpRaw False
      }

envOr :: String -> String -> IO String
envOr key fallback = fromMaybe fallback <$> lookupEnv key

readIntOr :: String -> Int -> Int
readIntOr s fallback =
  case reads s of
    [(n, "")] -> n
    _ -> fallback

parseBoolOr :: String -> Bool -> Bool
parseBoolOr s fallback =
  case T.toLower (T.pack s) of
    "true" -> True
    "1" -> True
    "yes" -> True
    "false" -> False
    "0" -> False
    "no" -> False
    _ -> fallback

parseBind :: String -> (String, Int)
parseBind s =
  case break (== ':') s of
    (host, ':' : portStr) | [(port, "")] <- reads portStr -> (host, port)
    _ -> ("127.0.0.1", 8080)
