-- | Workflow and revision persistence + import helpers.
module HwflServer.Workflows
  ( WorkflowId (..),
    RevisionId (..),
    WorkflowRow (..),
    RevisionRow (..),
    CreateWorkflowRequest (..),
    CreateRevisionRequest (..),
    WorkflowSummary (..),
    WorkflowDetail (..),
    RevisionResponse (..),
    RevisionFileEntry (..),
    RevisionFilesResponse (..),
    SoftDeleteResponse (..),
    WorkflowError (..),
    createWorkflow,
    listWorkflows,
    getWorkflow,
    softDeleteWorkflow,
    createRevision,
    createRevisionFromArchive,
    listRevisions,
    getRevision,
    checkRevision,
    materializeRevision,
    listRevisionFiles,
    readRevisionFile,
  )
where

import Control.Exception (try)
import Data.Aeson (FromJSON (..), ToJSON (..), Value, object, withObject, (.:), (.:?), (.=))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Functor.Contravariant ((>$<))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime)
import Data.UUID (UUID)
import Data.UUID.V4 (nextRandom)
import Hasql.Decoders qualified as D
import Hasql.Encoders qualified as E
import Hasql.Session qualified as Session
import Hasql.Statement qualified as Statement
import HwflServer.BlobStore (BlobId (..), BlobStore (..))
import HwflServer.Config (Config (..))
import HwflServer.Db (Db, TenantId (..), runSession)
import HwflServer.Hwfl.Bridge
  ( CheckErrorBody (..),
    CheckResult (..),
    checkProjectPath,
  )
import HwflServer.Sandbox
  ( ArchiveEntry (..),
    extractArchive,
    listArchiveEntries,
    packDirectory,
    readArchiveFile,
  )
import System.Directory
  ( doesDirectoryExist,
    makeAbsolute,
  )
import System.FilePath (joinPath, normalise, (</>))

newtype WorkflowId = WorkflowId {unWorkflowId :: UUID}
  deriving stock (Eq, Show)

newtype RevisionId = RevisionId {unRevisionId :: UUID}
  deriving stock (Eq, Show)

data WorkflowRow = WorkflowRow
  { wrId :: UUID,
    wrName :: Text,
    wrCreatedAt :: UTCTime,
    wrUpdatedAt :: UTCTime
  }
  deriving stock (Eq, Show)

data RevisionRow = RevisionRow
  { rrId :: UUID,
    rrWorkflowId :: UUID,
    rrBlobId :: Text,
    rrSource :: Text,
    rrEntryPath :: Maybe Text,
    rrCheckStatus :: Text,
    rrLastCheckAt :: Maybe UTCTime,
    rrLastCheckError :: Maybe Value,
    rrHwflVersion :: Maybe Text,
    rrCreatedAt :: UTCTime
  }
  deriving stock (Eq, Show)

data CreateWorkflowRequest = CreateWorkflowRequest
  { cwrName :: Text
  }
  deriving stock (Eq, Show)

instance FromJSON CreateWorkflowRequest where
  parseJSON = withObject "CreateWorkflowRequest" $ \o ->
    CreateWorkflowRequest <$> o .: "name"

data CreateRevisionRequest = CreateRevisionRequest
  { crrSource :: Text,
    crrFixtureKey :: Maybe Text,
    crrLocalPath :: Maybe Text,
    crrEntryPath :: Maybe Text
  }
  deriving stock (Eq, Show)

instance FromJSON CreateRevisionRequest where
  parseJSON = withObject "CreateRevisionRequest" $ \o -> do
    source <- o .: "source"
    fixtureKey <- o .:? "fixture_key"
    localPath <- optionalPath o
    entryPath <- o .:? "entry_path"
    pure (CreateRevisionRequest source fixtureKey localPath entryPath)
    where
      optionalPath o = do
        p1 <- o .:? "path"
        case p1 of
          Just t -> pure (Just t)
          Nothing -> o .:? "local_path"

data SoftDeleteResponse = SoftDeleteResponse
  { sdrOk :: Bool,
    sdrId :: UUID
  }
  deriving stock (Eq, Show)

instance ToJSON SoftDeleteResponse where
  toJSON r = object ["ok" .= r.sdrOk, "id" .= show r.sdrId]

data RevisionResponse = RevisionResponse
  { rresId :: UUID,
    rresWorkflowId :: UUID,
    rresBlobId :: Text,
    rresSource :: Text,
    rresEntryPath :: Maybe Text,
    rresCheckStatus :: Text,
    rresLastCheckAt :: Maybe UTCTime,
    rresLastCheckError :: Maybe Value,
    rresHwflVersion :: Maybe Text,
    rresCreatedAt :: UTCTime
  }
  deriving stock (Eq, Show)

instance ToJSON RevisionResponse where
  toJSON r =
    object
      [ "id" .= show r.rresId,
        "workflow_id" .= show r.rresWorkflowId,
        "blob_id" .= r.rresBlobId,
        "source" .= r.rresSource,
        "entry_path" .= r.rresEntryPath,
        "check_status" .= r.rresCheckStatus,
        "last_check_at" .= r.rresLastCheckAt,
        "last_check_error" .= r.rresLastCheckError,
        "hwfl_version" .= r.rresHwflVersion,
        "created_at" .= r.rresCreatedAt
      ]

revisionToResponse :: RevisionRow -> RevisionResponse
revisionToResponse r =
  RevisionResponse
    { rresId = r.rrId,
      rresWorkflowId = r.rrWorkflowId,
      rresBlobId = r.rrBlobId,
      rresSource = r.rrSource,
      rresEntryPath = r.rrEntryPath,
      rresCheckStatus = r.rrCheckStatus,
      rresLastCheckAt = r.rrLastCheckAt,
      rresLastCheckError = r.rrLastCheckError,
      rresHwflVersion = r.rrHwflVersion,
      rresCreatedAt = r.rrCreatedAt
    }

data WorkflowSummary = WorkflowSummary
  { wsId :: UUID,
    wsName :: Text,
    wsCreatedAt :: UTCTime,
    wsUpdatedAt :: UTCTime,
    wsLatestRevisionId :: Maybe UUID
  }
  deriving stock (Eq, Show)

instance ToJSON WorkflowSummary where
  toJSON w =
    object
      [ "id" .= show w.wsId,
        "name" .= w.wsName,
        "created_at" .= w.wsCreatedAt,
        "updated_at" .= w.wsUpdatedAt,
        "latest_revision_id" .= fmap show w.wsLatestRevisionId
      ]

data WorkflowDetail = WorkflowDetail
  { wdId :: UUID,
    wdName :: Text,
    wdCreatedAt :: UTCTime,
    wdUpdatedAt :: UTCTime,
    wdLatestRevision :: Maybe RevisionResponse
  }
  deriving stock (Eq, Show)

instance ToJSON WorkflowDetail where
  toJSON w =
    object
      [ "id" .= show w.wdId,
        "name" .= w.wdName,
        "created_at" .= w.wdCreatedAt,
        "updated_at" .= w.wdUpdatedAt,
        "latest_revision" .= w.wdLatestRevision
      ]

data RevisionFileEntry = RevisionFileEntry
  { rfePath :: Text,
    rfeKind :: Text,
    rfeSize :: Maybe Integer
  }
  deriving stock (Eq, Show)

instance ToJSON RevisionFileEntry where
  toJSON e =
    object $
      [ "path" .= e.rfePath,
        "kind" .= e.rfeKind
      ]
        ++ maybe [] (\s -> ["size" .= s]) e.rfeSize

data RevisionFilesResponse = RevisionFilesResponse
  { rfrRevisionId :: UUID,
    rfrEntryPath :: Maybe Text,
    rfrFiles :: [RevisionFileEntry]
  }
  deriving stock (Eq, Show)

instance ToJSON RevisionFilesResponse where
  toJSON r =
    object
      [ "revision_id" .= show r.rfrRevisionId,
        "entry_path" .= r.rfrEntryPath,
        "files" .= r.rfrFiles
      ]

data WorkflowError
  = WorkflowNotFound
  | RevisionNotFound
  | RevisionFileNotFound
  | ValidationError Text Text
  deriving stock (Eq, Show)

createWorkflow :: Db -> TenantId -> CreateWorkflowRequest -> IO (Either WorkflowError WorkflowSummary)
createWorkflow db tenant req = do
  let name = T.strip req.cwrName
  if T.null name
    then pure (Left (ValidationError "invalid_name" "workflow name must be non-empty"))
    else do
      row <-
        runSession db $
          Session.statement
            (unTenantId tenant, name)
            insertWorkflowStatement
      pure $
        Right
          WorkflowSummary
            { wsId = row.wrId,
              wsName = row.wrName,
              wsCreatedAt = row.wrCreatedAt,
              wsUpdatedAt = row.wrUpdatedAt,
              wsLatestRevisionId = Nothing
            }

listWorkflows :: Db -> TenantId -> IO [WorkflowSummary]
listWorkflows db tenant =
  runSession db $
    Session.statement (unTenantId tenant) listWorkflowsStatement

getWorkflow :: Db -> TenantId -> UUID -> IO (Either WorkflowError WorkflowDetail)
getWorkflow db tenant workflowId = do
  mRow <-
    runSession db $
      Session.statement
        (unTenantId tenant, workflowId)
        getWorkflowStatement
  case mRow of
    Nothing -> pure (Left WorkflowNotFound)
    Just row -> do
      mRev <-
        runSession db $
          Session.statement
            (unTenantId tenant, workflowId)
            latestRevisionStatement
      pure $
        Right
          WorkflowDetail
            { wdId = row.wrId,
              wdName = row.wrName,
              wdCreatedAt = row.wrCreatedAt,
              wdUpdatedAt = row.wrUpdatedAt,
              wdLatestRevision = fmap revisionToResponse mRev
            }

softDeleteWorkflow :: Db -> TenantId -> UUID -> IO (Either WorkflowError SoftDeleteResponse)
softDeleteWorkflow db tenant workflowId = do
  deleted <-
    runSession db $
      Session.statement
        (unTenantId tenant, workflowId)
        softDeleteWorkflowStatement
  pure $
    if deleted
      then Right SoftDeleteResponse {sdrOk = True, sdrId = workflowId}
      else Left WorkflowNotFound

createRevision ::
  Config ->
  Db ->
  BlobStore ->
  TenantId ->
  UUID ->
  CreateRevisionRequest ->
  IO (Either WorkflowError RevisionResponse)
createRevision cfg db store tenant workflowId req = do
  owned <- workflowOwned db tenant workflowId
  if not owned
    then pure (Left WorkflowNotFound)
    else case req.crrSource of
      "fixture" -> case req.crrFixtureKey of
        Nothing ->
          pure $
            Left (ValidationError "missing_fixture_key" "fixture_key is required for source=fixture")
        Just key -> do
          let fixtureDir = cfg.cfgFixturesDir </> T.unpack key
          exists <- doesDirectoryExist fixtureDir
          if not exists
            then
              pure $
                Left (ValidationError "unknown_fixture" ("unknown fixture: " <> key))
            else do
              archive <- packDirectory fixtureDir
              insertRevisionArchive db store tenant workflowId "fixture" req.crrEntryPath archive
      "local_path" -> case req.crrLocalPath of
        Nothing ->
          pure $
            Left (ValidationError "missing_path" "path is required for source=local_path")
        Just pathText -> do
          allowed <- resolveAllowedPath cfg (T.unpack pathText)
          case allowed of
            Left err -> pure (Left err)
            Right absPath -> do
              exists <- doesDirectoryExist absPath
              if not exists
                then
                  pure $
                    Left (ValidationError "path_not_found" "local_path directory not found")
                else do
                  archive <- packDirectory absPath
                  insertRevisionArchive db store tenant workflowId "local_path" req.crrEntryPath archive
      "upload" ->
        pure $
          Left
            ( ValidationError
                "use_octet_stream"
                "source=upload requires Content-Type: application/octet-stream body"
            )
      other ->
        pure $
          Left
            ( ValidationError
                "invalid_source"
                ("unsupported source: " <> other <> " (use fixture, local_path, or octet-stream upload)")
            )

createRevisionFromArchive ::
  Db ->
  BlobStore ->
  TenantId ->
  UUID ->
  Maybe Text ->
  ByteString ->
  IO (Either WorkflowError RevisionResponse)
createRevisionFromArchive db store tenant workflowId entryPath archive = do
  owned <- workflowOwned db tenant workflowId
  if not owned
    then pure (Left WorkflowNotFound)
    else
      if BS.null archive
        then pure (Left (ValidationError "empty_archive" "uploaded archive is empty"))
        else insertRevisionArchive db store tenant workflowId "upload" entryPath archive

insertRevisionArchive ::
  Db ->
  BlobStore ->
  TenantId ->
  UUID ->
  Text ->
  Maybe Text ->
  ByteString ->
  IO (Either WorkflowError RevisionResponse)
insertRevisionArchive db store tenant workflowId source entryPath archive = do
  blobId <- store.bsPut archive
  row <-
    runSession db $
      Session.statement
        ( unTenantId tenant,
          workflowId,
          unBlobId blobId,
          source,
          entryPath
        )
        insertRevisionStatement
  _ <-
    runSession db $
      Session.statement
        (unTenantId tenant, workflowId)
        touchWorkflowStatement
  pure (Right (revisionToResponse row))

listRevisions :: Db -> TenantId -> UUID -> IO (Either WorkflowError [RevisionResponse])
listRevisions db tenant workflowId = do
  owned <- workflowOwned db tenant workflowId
  if not owned
    then pure (Left WorkflowNotFound)
    else do
      rows <-
        runSession db $
          Session.statement
            (unTenantId tenant, workflowId)
            listRevisionsStatement
      pure (Right (map revisionToResponse rows))

getRevision :: Db -> TenantId -> UUID -> UUID -> IO (Either WorkflowError RevisionResponse)
getRevision db tenant workflowId revisionId = do
  mRow <-
    runSession db $
      Session.statement
        (unTenantId tenant, workflowId, revisionId)
        getRevisionStatement
  pure $ case mRow of
    Nothing -> Left RevisionNotFound
    Just row -> Right (revisionToResponse row)

materializeRevision ::
  FilePath ->
  BlobStore ->
  TenantId ->
  RevisionRow ->
  IO FilePath
materializeRevision dataRoot store tenant rev = do
  archive <- store.bsGet (BlobId rev.rrBlobId)
  runId <- nextRandom
  let sandboxRoot =
        dataRoot
          </> "sandboxes"
          </> show (unTenantId tenant)
          </> show runId
      projectDir = sandboxRoot </> "project"
  extractArchive archive projectDir
  pure projectDir

checkRevision ::
  Config ->
  Db ->
  BlobStore ->
  TenantId ->
  UUID ->
  UUID ->
  IO (Either WorkflowError CheckResult)
checkRevision cfg db store tenant workflowId revisionId = do
  mRow <-
    runSession db $
      Session.statement
        (unTenantId tenant, workflowId, revisionId)
        getRevisionStatement
  case mRow of
    Nothing -> pure (Left RevisionNotFound)
    Just rev -> do
      projectDir <- materializeRevision cfg.cfgDataRoot store tenant rev
      result <- checkProjectPath projectDir
      case result of
        CheckOk {} -> do
          _ <-
            runSession db $
              Session.statement
                (unTenantId tenant, revisionId, "ok" :: Text, Nothing :: Maybe Value)
                updateCheckStatement
          pure (Right result)
        CheckFailed err -> do
          let errJson =
                object
                  [ "code" .= err.ceCode,
                    "message" .= err.ceMessage
                  ]
          _ <-
            runSession db $
              Session.statement
                (unTenantId tenant, revisionId, "failed" :: Text, Just errJson)
                updateCheckStatement
          pure (Right result)

listRevisionFiles ::
  Db ->
  BlobStore ->
  TenantId ->
  UUID ->
  UUID ->
  IO (Either WorkflowError RevisionFilesResponse)
listRevisionFiles db store tenant workflowId revisionId = do
  result <- loadRevisionBlob db store tenant workflowId revisionId
  pure $ case result of
    Left err -> Left err
    Right (rev, archive) -> case listArchiveEntries archive of
      Left msg -> Left (ValidationError "invalid_archive" msg)
      Right entries ->
        Right
          RevisionFilesResponse
            { rfrRevisionId = revisionId,
              rfrEntryPath = rev.rrEntryPath,
              rfrFiles = map toRevisionFileEntry (reverse entries)
            }

readRevisionFile ::
  Db ->
  BlobStore ->
  TenantId ->
  UUID ->
  UUID ->
  [Text] ->
  IO (Either WorkflowError ByteString)
readRevisionFile db store tenant workflowId revisionId pathSegments = do
  let relPath = joinPath (map T.unpack pathSegments)
  if null pathSegments
    then pure (Left (ValidationError "invalid_path" "file path is required"))
    else do
      result <- loadRevisionBlob db store tenant workflowId revisionId
      case result of
        Left err -> pure (Left err)
        Right (_rev, archive) -> case readArchiveFile archive relPath of
          Left "file not found in tip archive" -> pure (Left RevisionFileNotFound)
          Left "path is a directory" ->
            pure (Left (ValidationError "is_directory" "path is a directory"))
          Left "invalid path" ->
            pure (Left (ValidationError "invalid_path" "invalid path"))
          Left msg -> pure (Left (ValidationError "invalid_archive" msg))
          Right bytes -> pure (Right bytes)

loadRevisionBlob ::
  Db ->
  BlobStore ->
  TenantId ->
  UUID ->
  UUID ->
  IO (Either WorkflowError (RevisionRow, ByteString))
loadRevisionBlob db store tenant workflowId revisionId = do
  owned <- workflowOwned db tenant workflowId
  if not owned
    then pure (Left WorkflowNotFound)
    else do
      mRow <-
        runSession db $
          Session.statement
            (unTenantId tenant, workflowId, revisionId)
            getRevisionStatement
      case mRow of
        Nothing -> pure (Left RevisionNotFound)
        Just rev -> do
          archive <- store.bsGet (BlobId rev.rrBlobId)
          pure (Right (rev, archive))

toRevisionFileEntry :: ArchiveEntry -> RevisionFileEntry
toRevisionFileEntry e =
  RevisionFileEntry
    { rfePath = T.pack e.aePath,
      rfeKind = e.aeKind,
      rfeSize = e.aeSize
    }

workflowOwned :: Db -> TenantId -> UUID -> IO Bool
workflowOwned db tenant workflowId =
  runSession db $
    Session.statement
      (unTenantId tenant, workflowId)
      workflowExistsStatement

resolveAllowedPath :: Config -> FilePath -> IO (Either WorkflowError FilePath)
resolveAllowedPath cfg path = do
  let roots = cfg.cfgLocalImportRoots
  if null roots
    then
      pure $
        Left
          ( ValidationError
              "local_path_disabled"
              "local_path import is disabled (set HWFL_SERVER_LOCAL_IMPORT_ROOTS)"
          )
    else do
      absPathResult <- try @IOError (makeAbsolute (normalise path))
      case absPathResult of
        Left _ ->
          pure $
            Left (ValidationError "invalid_path" "could not resolve local_path")
        Right absPath -> do
          absRoots <- mapM (fmap normalise . makeAbsolute) roots
          if any (\root -> root `isPrefixPathOf` absPath) absRoots
            then pure (Right absPath)
            else
              pure $
                Left
                  ( ValidationError
                      "path_not_allowlisted"
                      "local_path is outside configured import roots"
                  )

isPrefixPathOf :: FilePath -> FilePath -> Bool
isPrefixPathOf root path =
  let root' = normalise root
      path' = normalise path
   in root' == path'
        || T.pack (root' <> "/") `T.isPrefixOf` T.pack path'

--------------------------------------------------------------------------------
-- Statements

workflowRowDecoder :: D.Row WorkflowRow
workflowRowDecoder =
  WorkflowRow
    <$> D.column (D.nonNullable D.uuid)
    <*> D.column (D.nonNullable D.text)
    <*> D.column (D.nonNullable D.timestamptz)
    <*> D.column (D.nonNullable D.timestamptz)

revisionRowDecoder :: D.Row RevisionRow
revisionRowDecoder =
  RevisionRow
    <$> D.column (D.nonNullable D.uuid)
    <*> D.column (D.nonNullable D.uuid)
    <*> D.column (D.nonNullable D.text)
    <*> D.column (D.nonNullable D.text)
    <*> D.column (D.nullable D.text)
    <*> D.column (D.nonNullable D.text)
    <*> D.column (D.nullable D.timestamptz)
    <*> D.column (D.nullable D.jsonb)
    <*> D.column (D.nullable D.text)
    <*> D.column (D.nonNullable D.timestamptz)

insertWorkflowStatement :: Statement.Statement (UUID, Text) WorkflowRow
insertWorkflowStatement =
  Statement.preparable
    "INSERT INTO workflows (tenant_id, name) \
    \VALUES ($1, $2) \
    \RETURNING id, name, created_at, updated_at"
    ( (fst >$< E.param (E.nonNullable E.uuid))
        <> (snd >$< E.param (E.nonNullable E.text))
    )
    (D.singleRow workflowRowDecoder)

listWorkflowsStatement :: Statement.Statement UUID [WorkflowSummary]
listWorkflowsStatement =
  Statement.preparable
    "SELECT w.id, w.name, w.created_at, w.updated_at, \
    \  ( SELECT r.id FROM workflow_revisions r \
    \    WHERE r.workflow_id = w.id AND r.tenant_id = w.tenant_id \
    \    ORDER BY r.created_at DESC LIMIT 1 \
    \  ) AS latest_revision_id \
    \FROM workflows w \
    \WHERE w.tenant_id = $1 AND w.deleted_at IS NULL \
    \ORDER BY w.created_at DESC"
    (E.param (E.nonNullable E.uuid))
    ( D.rowList $
        WorkflowSummary
          <$> D.column (D.nonNullable D.uuid)
          <*> D.column (D.nonNullable D.text)
          <*> D.column (D.nonNullable D.timestamptz)
          <*> D.column (D.nonNullable D.timestamptz)
          <*> D.column (D.nullable D.uuid)
    )

getWorkflowStatement :: Statement.Statement (UUID, UUID) (Maybe WorkflowRow)
getWorkflowStatement =
  Statement.preparable
    "SELECT id, name, created_at, updated_at \
    \FROM workflows \
    \WHERE tenant_id = $1 AND id = $2 AND deleted_at IS NULL"
    ( (fst >$< E.param (E.nonNullable E.uuid))
        <> (snd >$< E.param (E.nonNullable E.uuid))
    )
    (D.rowMaybe workflowRowDecoder)

softDeleteWorkflowStatement :: Statement.Statement (UUID, UUID) Bool
softDeleteWorkflowStatement =
  Statement.preparable
    "UPDATE workflows \
    \SET deleted_at = now(), updated_at = now() \
    \WHERE tenant_id = $1 AND id = $2 AND deleted_at IS NULL \
    \RETURNING true"
    ( (fst >$< E.param (E.nonNullable E.uuid))
        <> (snd >$< E.param (E.nonNullable E.uuid))
    )
    (fmap (maybe False (const True)) (D.rowMaybe (D.column (D.nonNullable D.bool))))

workflowExistsStatement :: Statement.Statement (UUID, UUID) Bool
workflowExistsStatement =
  Statement.preparable
    "SELECT EXISTS ( \
    \  SELECT 1 FROM workflows \
    \  WHERE tenant_id = $1 AND id = $2 AND deleted_at IS NULL \
    \)"
    ( (fst >$< E.param (E.nonNullable E.uuid))
        <> (snd >$< E.param (E.nonNullable E.uuid))
    )
    (D.singleRow (D.column (D.nonNullable D.bool)))

insertRevisionStatement ::
  Statement.Statement
    (UUID, UUID, Text, Text, Maybe Text)
    RevisionRow
insertRevisionStatement =
  Statement.preparable
    "INSERT INTO workflow_revisions \
    \  (tenant_id, workflow_id, blob_id, source, entry_path) \
    \VALUES ($1, $2, $3, $4, $5) \
    \RETURNING id, workflow_id, blob_id, source, entry_path, \
    \  check_status, last_check_at, last_check_error, hwfl_version, created_at"
    ( ((\(a, _, _, _, _) -> a) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, b, _, _, _) -> b) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, _, c, _, _) -> c) >$< E.param (E.nonNullable E.text))
        <> ((\(_, _, _, d, _) -> d) >$< E.param (E.nonNullable E.text))
        <> ((\(_, _, _, _, e) -> e) >$< E.param (E.nullable E.text))
    )
    (D.singleRow revisionRowDecoder)

touchWorkflowStatement :: Statement.Statement (UUID, UUID) ()
touchWorkflowStatement =
  Statement.preparable
    "UPDATE workflows SET updated_at = now() \
    \WHERE tenant_id = $1 AND id = $2 AND deleted_at IS NULL"
    ( (fst >$< E.param (E.nonNullable E.uuid))
        <> (snd >$< E.param (E.nonNullable E.uuid))
    )
    D.noResult

latestRevisionStatement :: Statement.Statement (UUID, UUID) (Maybe RevisionRow)
latestRevisionStatement =
  Statement.preparable
    "SELECT id, workflow_id, blob_id, source, entry_path, \
    \  check_status, last_check_at, last_check_error, hwfl_version, created_at \
    \FROM workflow_revisions \
    \WHERE tenant_id = $1 AND workflow_id = $2 \
    \ORDER BY created_at DESC \
    \LIMIT 1"
    ( (fst >$< E.param (E.nonNullable E.uuid))
        <> (snd >$< E.param (E.nonNullable E.uuid))
    )
    (D.rowMaybe revisionRowDecoder)

listRevisionsStatement :: Statement.Statement (UUID, UUID) [RevisionRow]
listRevisionsStatement =
  Statement.preparable
    "SELECT id, workflow_id, blob_id, source, entry_path, \
    \  check_status, last_check_at, last_check_error, hwfl_version, created_at \
    \FROM workflow_revisions \
    \WHERE tenant_id = $1 AND workflow_id = $2 \
    \ORDER BY created_at DESC"
    ( (fst >$< E.param (E.nonNullable E.uuid))
        <> (snd >$< E.param (E.nonNullable E.uuid))
    )
    (D.rowList revisionRowDecoder)

getRevisionStatement :: Statement.Statement (UUID, UUID, UUID) (Maybe RevisionRow)
getRevisionStatement =
  Statement.preparable
    "SELECT id, workflow_id, blob_id, source, entry_path, \
    \  check_status, last_check_at, last_check_error, hwfl_version, created_at \
    \FROM workflow_revisions \
    \WHERE tenant_id = $1 AND workflow_id = $2 AND id = $3"
    ( ((\(a, _, _) -> a) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, b, _) -> b) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, _, c) -> c) >$< E.param (E.nonNullable E.uuid))
    )
    (D.rowMaybe revisionRowDecoder)

updateCheckStatement :: Statement.Statement (UUID, UUID, Text, Maybe Value) ()
updateCheckStatement =
  Statement.preparable
    "UPDATE workflow_revisions \
    \SET check_status = $3, \
    \    last_check_at = now(), \
    \    last_check_error = $4 \
    \WHERE tenant_id = $1 AND id = $2"
    ( ((\(a, _, _, _) -> a) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, b, _, _) -> b) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, _, c, _) -> c) >$< E.param (E.nonNullable E.text))
        <> ((\(_, _, _, d) -> d) >$< E.param (E.nullable E.jsonb))
    )
    D.noResult
