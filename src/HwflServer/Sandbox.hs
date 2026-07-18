-- | Warm sandbox materialization under DATA_ROOT.
module HwflServer.Sandbox
  ( materializeFixture,
    packDirectory,
    extractArchive,
  )
where

import Codec.Archive.Tar qualified as Tar
import Control.Monad (when)
import Data.ByteString (ByteString)
import Data.ByteString.Lazy qualified as LBS
import Data.UUID.V4 (nextRandom)
import HwflServer.BlobStore (BlobId, BlobStore (..))
import HwflServer.Db (TenantId (..))
import System.Directory
  ( createDirectoryIfMissing,
    doesDirectoryExist,
    listDirectory,
  )
import System.FilePath ((</>))

-- | Pack a fixture into the BlobStore and extract it under
-- @{dataRoot}/sandboxes/{tenant}/{id}/project@.
materializeFixture ::
  FilePath ->
  BlobStore ->
  TenantId ->
  FilePath ->
  IO (BlobId, FilePath)
materializeFixture dataRoot store tenantId fixtureDir = do
  exists <- doesDirectoryExist fixtureDir
  when (not exists) $
    fail ("fixture directory not found: " <> fixtureDir)
  archive <- packDirectory fixtureDir
  blobId <- store.bsPut archive
  runId <- nextRandom
  let sandboxRoot =
        dataRoot
          </> "sandboxes"
          </> show (unTenantId tenantId)
          </> show runId
      projectDir = sandboxRoot </> "project"
  createDirectoryIfMissing True sandboxRoot
  extractArchive archive projectDir
  pure (blobId, projectDir)

-- | Create an uncompressed ustar archive of @root@ (entries relative to root).
packDirectory :: FilePath -> IO ByteString
packDirectory root = do
  entries <- Tar.pack root =<< listRelative root
  pure (LBS.toStrict (Tar.write entries))

extractArchive :: ByteString -> FilePath -> IO ()
extractArchive archive dest = do
  createDirectoryIfMissing True dest
  Tar.unpack dest (Tar.read (LBS.fromStrict archive))

listRelative :: FilePath -> IO [FilePath]
listRelative root = go ""
  where
    go rel = do
      let absPath = if null rel then root else root </> rel
      names <- listDirectory absPath
      fmap concat $
        mapM
          ( \name -> do
              let childRel = if null rel then name else rel </> name
                  childAbs = root </> childRel
              isDir <- doesDirectoryExist childAbs
              if isDir
                then go childRel
                else pure [childRel]
          )
          names
