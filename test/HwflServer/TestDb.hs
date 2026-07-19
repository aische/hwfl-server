-- | Shared Postgres fixture for integration tests.
--
-- Uses database @hwfl_server_test@ by default so @cabal test@ cannot
-- pollute the server's @hwfl_server@ data. Override with
-- @HWFL_SERVER_TEST_DATABASE_URL@.
module HwflServer.TestDb
  ( defaultTestDatabaseUrl,
    testDatabaseUrl,
    withTestDb,
  )
where

import Control.Exception (finally, try)
import Data.Text (Text)
import Data.Text qualified as T
import HwflServer.Db
  ( Db,
    TenantId,
    closeDb,
    connectDb,
    defaultTenantId,
    ensureSchema,
    truncateAppTables,
  )
import System.Environment (lookupEnv)
import Test.Hspec (pendingWith)

defaultTestDatabaseUrl :: Text
defaultTestDatabaseUrl =
  "postgres://hwfl:hwfl@localhost:5433/hwfl_server_test"

-- | Resolve the test database URL (never defaults to the server DB).
testDatabaseUrl :: IO Text
testDatabaseUrl = do
  mUrl <- lookupEnv "HWFL_SERVER_TEST_DATABASE_URL"
  pure $ maybe defaultTestDatabaseUrl T.pack mUrl

-- | Connect to the test DB, apply schema if needed, truncate app tables,
-- then run @action@. Pending if Postgres is unreachable.
withTestDb :: (Text -> Db -> TenantId -> IO ()) -> IO ()
withTestDb action = do
  url <- testDatabaseUrl
  connected <- try @IOError (connectDb url)
  case connected of
    Left _ ->
      pendingWith
        "Postgres test DB not reachable; docker compose up -d and ensure \
        \database hwfl_server_test exists"
    Right db ->
      ( do
          ensureSchema db "sql/schema.sql"
          truncateAppTables db
          tenantId <- defaultTenantId db
          action url db tenantId
      )
        `finally` closeDb db
