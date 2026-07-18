-- | Warm sandbox materialization under DATA_ROOT.
module HwflServer.Sandbox
  ( materializeFixture,
    ensureWarmRunSandbox,
    restoreRunStoreArtifacts,
    tearDownSandbox,
    packDirectory,
    packWorkspaceTipArchive,
    extractArchive,
    listArchiveEntries,
    readArchiveFile,
    ArchiveEntry (..),
    WarmSandbox (..),
  )
where

import Codec.Archive.Tar qualified as Tar
import Control.Monad (when)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as LBS
import Data.List (find)
import Data.Text (Text)
import Data.Text qualified as T
import Data.UUID (UUID)
import Data.UUID.V4 (nextRandom)
import HwflServer.BlobStore (BlobId (..), BlobStore (..))
import HwflServer.Db (TenantId (..))
import System.Directory
  ( createDirectoryIfMissing,
    doesDirectoryExist,
    listDirectory,
    removePathForcibly,
  )
import System.FilePath (joinPath, normalise, splitDirectories, (</>))

data WarmSandbox = WarmSandbox
  { wsRoot :: FilePath,
    wsProjectDir :: FilePath,
    wsWorkspaceDir :: FilePath,
    -- | True when the sandbox was freshly materialized (not reused warm path).
    wsRematerialized :: Bool
  }
  deriving stock (Eq, Show)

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

-- | Materialize revision + optional tip under a stable run sandbox path.
-- Reuses an existing valid sandbox when @mExisting@ still exists.
ensureWarmRunSandbox ::
  FilePath ->
  TenantId ->
  UUID ->
  ByteString ->
  Maybe ByteString ->
  Maybe FilePath ->
  IO WarmSandbox
ensureWarmRunSandbox dataRoot tenant runId revisionArchive mTipArchive mExisting = do
  case mExisting of
    Just existing -> do
      stillThere <- doesDirectoryExist existing
      let projectDir = existing </> "project"
          workspaceDir = existing </> "workspace"
      projectOk <- doesDirectoryExist projectDir
      workspaceOk <- doesDirectoryExist workspaceDir
      if stillThere && projectOk && workspaceOk
        then
          pure
            WarmSandbox
              { wsRoot = existing,
                wsProjectDir = projectDir,
                wsWorkspaceDir = workspaceDir,
                wsRematerialized = False
              }
        else materialize
    Nothing -> materialize
  where
    materialize = do
      let sandboxRoot =
            dataRoot
              </> "sandboxes"
              </> show (unTenantId tenant)
              </> show runId
          projectDir = sandboxRoot </> "project"
          workspaceDir = sandboxRoot </> "workspace"
      removePathForcibly sandboxRoot
      createDirectoryIfMissing True sandboxRoot
      extractArchive revisionArchive projectDir
      createDirectoryIfMissing True workspaceDir
      case mTipArchive of
        Nothing -> pure ()
        Just tipArchive -> extractArchive tipArchive workspaceDir
      pure
        WarmSandbox
          { wsRoot = sandboxRoot,
            wsProjectDir = projectDir,
            wsWorkspaceDir = workspaceDir,
            wsRematerialized = True
          }

-- | Restore hwfl FS run-store files from BlobStore checkpoints into a warm
-- workspace (needed after idle TTL tear-down / crash rehydrate).
restoreRunStoreArtifacts ::
  BlobStore ->
  WarmSandbox ->
  Text ->
  Maybe Text ->
  Maybe Text ->
  Maybe Text ->
  IO ()
restoreRunStoreArtifacts store warm hwflRunId mMeta mSnap mSpans = do
  let runDir =
        warm.wsWorkspaceDir
          </> ".hwfl"
          </> "runs"
          </> T.unpack hwflRunId
  createDirectoryIfMissing True runDir
  writeBlobFile store mMeta (runDir </> "meta.json")
  writeBlobFile store mSnap (runDir </> "snapshot.json")
  writeBlobFile store mSpans (runDir </> "spans.jsonl")

writeBlobFile :: BlobStore -> Maybe Text -> FilePath -> IO ()
writeBlobFile _ Nothing _ = pure ()
writeBlobFile store (Just blobId) path = do
  bytes <- store.bsGet (BlobId blobId)
  BS.writeFile path bytes

tearDownSandbox :: FilePath -> IO ()
tearDownSandbox path = removePathForcibly path

-- | Create an uncompressed ustar archive of @root@ (entries relative to root).
packDirectory :: FilePath -> IO ByteString
packDirectory root = do
  entries <- Tar.pack root =<< listRelative root
  pure (LBS.toStrict (Tar.write entries))

-- | Pack a warm workspace for tip persistence, omitting @.hwfl/@ run-store data.
packWorkspaceTipArchive :: FilePath -> IO ByteString
packWorkspaceTipArchive root = do
  entries <- Tar.pack root =<< listRelativeFiltered (not . isHwflRelative) root
  pure (LBS.toStrict (Tar.write entries))

extractArchive :: ByteString -> FilePath -> IO ()
extractArchive archive dest = do
  createDirectoryIfMissing True dest
  Tar.unpack dest (Tar.read (LBS.fromStrict archive))

data ArchiveEntry = ArchiveEntry
  { aePath :: FilePath,
    aeKind :: Text,
    aeSize :: Maybe Integer
  }
  deriving stock (Eq, Show)

-- | List file/directory entries inside an uncompressed ustar archive.
listArchiveEntries :: ByteString -> Either Text [ArchiveEntry]
listArchiveEntries archive =
  Tar.foldEntries
    (\e acc -> case acc of
        Left err -> Left err
        Right xs -> Right (entryToArchiveEntry e : xs))
    (Right [])
    (\err -> Left (T.pack (show err)))
    (Tar.read (LBS.fromStrict archive))

-- | Read one normal file from an uncompressed ustar archive.
readArchiveFile :: ByteString -> FilePath -> Either Text ByteString
readArchiveFile archive rawPath = do
  rel <- sanitizeArchivePath rawPath
  entries <-
    Tar.foldEntries
      (\e acc -> case acc of
          Left err -> Left err
          Right xs -> Right (e : xs))
      (Right [])
      (\err -> Left (T.pack (show err)))
      (Tar.read (LBS.fromStrict archive))
  case find (\e -> normalise (Tar.entryPath e) == normalise rel) entries of
    Nothing -> Left "file not found in tip archive"
    Just e -> case Tar.entryContent e of
      Tar.NormalFile content _ -> Right (LBS.toStrict content)
      Tar.Directory -> Left "path is a directory"
      _ -> Left "unsupported archive entry type"

entryToArchiveEntry :: Tar.Entry -> ArchiveEntry
entryToArchiveEntry e =
  case Tar.entryContent e of
    Tar.NormalFile _ size ->
      ArchiveEntry
        { aePath = Tar.entryPath e,
          aeKind = "file",
          aeSize = Just (fromIntegral size)
        }
    Tar.Directory ->
      ArchiveEntry
        { aePath = Tar.entryPath e,
          aeKind = "directory",
          aeSize = Nothing
        }
    _ ->
      ArchiveEntry
        { aePath = Tar.entryPath e,
          aeKind = "other",
          aeSize = Nothing
        }

sanitizeArchivePath :: FilePath -> Either Text FilePath
sanitizeArchivePath raw =
  let parts = splitDirectories (normalise raw)
   in if null parts || any unsafe parts
        then Left "invalid path"
        else Right (joinPath parts)
  where
    unsafe p = p == ".." || p == "/" || p == "\\"

listRelative :: FilePath -> IO [FilePath]
listRelative = listRelativeFiltered (const True)

-- | List files under @root@ as paths relative to root, keeping only entries
-- for which @keep@ is true (directories that fail @keep@ are not descended).
listRelativeFiltered :: (FilePath -> Bool) -> FilePath -> IO [FilePath]
listRelativeFiltered keep root = go ""
  where
    go rel = do
      let absPath = if null rel then root else root </> rel
      names <- listDirectory absPath
      fmap concat $
        mapM
          ( \name -> do
              let childRel = if null rel then name else rel </> name
                  childAbs = root </> childRel
              if not (keep childRel)
                then pure []
                else do
                  isDir <- doesDirectoryExist childAbs
                  if isDir
                    then go childRel
                    else pure [childRel]
          )
          names

-- | True when the relative path is under @.hwfl/@ (run-store).
isHwflRelative :: FilePath -> Bool
isHwflRelative rel =
  case splitDirectories rel of
    (".hwfl" : _) -> True
    _ -> False
