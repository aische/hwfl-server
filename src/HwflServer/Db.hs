-- | Postgres access via hasql (pooled connections).
module HwflServer.Db
  ( Db (..),
    TenantId (..),
    connectDb,
    closeDb,
    runSession,
    ensureSchema,
    truncateAppTables,
    defaultTenantId,
    pingDb,
  )
where

import Data.ByteString qualified as BS
import Data.Int (Int32)
import Data.Text (Text)
import Data.Text.Encoding qualified as TE
import Data.UUID (UUID)
import Hasql.Connection.Settings qualified as Settings
import Hasql.Decoders qualified as D
import Hasql.Encoders qualified as E
import Hasql.Pool (Pool, UsageError)
import Hasql.Pool qualified as Pool
import Hasql.Pool.Config qualified as PoolConfig
import Hasql.Session (Session)
import Hasql.Session qualified as Session
import Hasql.Statement qualified as Statement

newtype TenantId = TenantId {unTenantId :: UUID}
  deriving stock (Eq, Show)

newtype Db = Db
  { dbPool :: Pool
  }

-- | Build a small connection pool from a Postgres URI / keyword string.
connectDb :: Text -> IO Db
connectDb url = do
  let connSettings = Settings.connectionString url
      poolConfig =
        PoolConfig.settings
          [ PoolConfig.size 10,
            PoolConfig.staticConnectionSettings connSettings
          ]
  pool <- Pool.acquire poolConfig
  -- Fail fast if the database is unreachable.
  _ <- runSession (Db pool) (pure ())
  pure (Db pool)

closeDb :: Db -> IO ()
closeDb db = Pool.release db.dbPool

runSession :: Db -> Session a -> IO a
runSession db session = do
  result <- Pool.use db.dbPool session
  case result of
    Left err -> fail (formatUsageError err)
    Right value -> pure value

formatUsageError :: UsageError -> String
formatUsageError = show

-- | Apply @sql/schema.sql@ once when the @tenants@ table is missing, then
-- run additive migrations for existing databases.
ensureSchema :: Db -> FilePath -> IO ()
ensureSchema db schemaPath = do
  exists <- runSession db (Session.statement () tenantsExistsStatement)
  if exists
    then pure ()
    else do
      sql <- TE.decodeUtf8 <$> BS.readFile schemaPath
      runSession db (Session.script sql)
  ensureAdditiveMigrations db

-- | Idempotent column / constraint upgrades for DBs created from older schemas.
ensureAdditiveMigrations :: Db -> IO ()
ensureAdditiveMigrations db =
  runSession db $
    Session.script
      "ALTER TABLE runs ADD COLUMN IF NOT EXISTS choice_options jsonb;\
      \ALTER TABLE runs DROP CONSTRAINT IF EXISTS runs_status_check;\
      \ALTER TABLE runs ADD CONSTRAINT runs_status_check CHECK (\
      \  status IN (\
      \    'queued', 'starting', 'running', 'paused',\
      \    'awaiting_confirm', 'awaiting_choice', 'awaiting_input',\
      \    'awaiting_extend',\
      \    'completed', 'failed', 'cancelled'\
      \  )\
      \);"

-- | Wipe tenant-owned tables for hermetic tests. Keeps @tenants@.
truncateAppTables :: Db -> IO ()
truncateAppTables db =
  runSession db $
    Session.script
      "TRUNCATE approve_events, jobs, runs, \
      \  workspace_tips, workspaces, workflow_revisions, workflows \
      \RESTART IDENTITY CASCADE"

pingDb :: Db -> IO Bool
pingDb db = do
  one <- runSession db (Session.statement () pingStatement)
  pure (one == 1)

defaultTenantId :: Db -> IO TenantId
defaultTenantId db = do
  tid <-
    runSession db $
      Session.statement ("default" :: Text) defaultTenantStatement
  pure (TenantId tid)

tenantsExistsStatement :: Statement.Statement () Bool
tenantsExistsStatement =
  Statement.preparable
    "SELECT EXISTS (\
    \  SELECT 1 FROM information_schema.tables \
    \  WHERE table_schema = 'public' AND table_name = 'tenants'\
    \)"
    E.noParams
    (D.singleRow (D.column (D.nonNullable D.bool)))

pingStatement :: Statement.Statement () Int32
pingStatement =
  Statement.preparable
    "SELECT 1"
    E.noParams
    (D.singleRow (D.column (D.nonNullable D.int4)))

defaultTenantStatement :: Statement.Statement Text UUID
defaultTenantStatement =
  Statement.preparable
    "SELECT id FROM tenants WHERE slug = $1 AND deleted_at IS NULL"
    (E.param (E.nonNullable E.text))
    (D.singleRow (D.column (D.nonNullable D.uuid)))
