-- | Application wiring: config, DB, BlobStore, Warp.
module HwflServer.App
  ( runApp,
  )
where

import Control.Exception (bracket)
import Data.String (fromString)
import HwflServer.Api (Env (..), app)
import HwflServer.BlobStore (newFsBlobStore)
import HwflServer.Config (Config (..), loadConfig)
import HwflServer.Db
  ( closeDb,
    connectDb,
    defaultTenantId,
    ensureSchema,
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
import Text.Printf (printf)

runApp :: IO ()
runApp = do
  cfg <- loadConfig
  prepareDataRoot cfg.cfgDataRoot
  bracket (connectDb cfg.cfgDatabaseUrl) closeDb $ \db -> do
    ensureSchema db cfg.cfgSchemaPath
    tenantId <- defaultTenantId db
    blobStore <- newFsBlobStore (cfg.cfgDataRoot </> "blobs")
    let env =
          Env
            { envConfig = cfg,
              envDb = db,
              envBlobStore = blobStore,
              envTenantId = tenantId
            }
        settings =
          setPort cfg.cfgBindPort $
            setHost (fromString cfg.cfgBindHost) defaultSettings
    printf "hwfl-server listening on %s:%d\n" cfg.cfgBindHost cfg.cfgBindPort
    hFlush stdout
    runSettings settings (app env)

prepareDataRoot :: FilePath -> IO ()
prepareDataRoot root = do
  createDirectoryIfMissing True root
  createDirectoryIfMissing True (root </> "blobs")
  createDirectoryIfMissing True (root </> "sandboxes")
  createDirectoryIfMissing True (root </> "scratch")
