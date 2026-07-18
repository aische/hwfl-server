-- | Postgres connection and early-dev schema apply (wipe + re-apply).
module HwflServer.Db
  ( Db (..),
    TenantId (..),
    connectDb,
    closeDb,
    ensureSchema,
    defaultTenantId,
    pingDb,
  )
where

import Data.ByteString qualified as BS
import Data.Text (Text)
import Data.Text.Encoding qualified as TE
import Data.UUID (UUID)
import Database.PostgreSQL.Simple
  ( Connection,
    Only (..),
    close,
    connectPostgreSQL,
    execute_,
    query,
    query_,
  )
import Database.PostgreSQL.Simple.Types (Query (..))

newtype TenantId = TenantId {unTenantId :: UUID}
  deriving stock (Eq, Show)

data Db = Db
  { dbConn :: Connection
  }

connectDb :: Text -> IO Db
connectDb url = Db <$> connectPostgreSQL (TE.encodeUtf8 url)

closeDb :: Db -> IO ()
closeDb db = close db.dbConn

-- | Apply @sql/schema.sql@ once when the @tenants@ table is missing.
ensureSchema :: Db -> FilePath -> IO ()
ensureSchema db schemaPath = do
  [[exists]] <-
    query_
      db.dbConn
      "SELECT EXISTS (\
      \  SELECT 1 FROM information_schema.tables \
      \  WHERE table_schema = 'public' AND table_name = 'tenants'\
      \)"
  if exists
    then pure ()
    else do
      sql <- BS.readFile schemaPath
      _ <- execute_ db.dbConn (Query sql)
      pure ()

pingDb :: Db -> IO Bool
pingDb db = do
  [[one]] <- query_ db.dbConn "SELECT 1" :: IO [[Int]]
  pure (one == 1)

defaultTenantId :: Db -> IO TenantId
defaultTenantId db = do
  rows <-
    query
      db.dbConn
      "SELECT id FROM tenants WHERE slug = ? AND deleted_at IS NULL"
      (Only ("default" :: Text)) ::
      IO [Only UUID]
  case rows of
    [Only tid] -> pure (TenantId tid)
    _ -> fail "default tenant not found; apply sql/schema.sql"
