-- | Workspace and tip persistence + archive upload helpers.
module HwflServer.Workspaces
  ( WorkspaceId (..),
    TipId (..),
    WorkspaceRow (..),
    TipRow (..),
    CreateWorkspaceRequest (..),
    SoftDeleteResponse (..),
    TipResponse (..),
    TipFileEntry (..),
    TipFilesResponse (..),
    WorkspaceSummary (..),
    WorkspaceDetail (..),
    WorkspaceError (..),
    createWorkspace,
    listWorkspaces,
    getWorkspace,
    softDeleteWorkspace,
    createTipFromArchive,
    createTipFromArchiveWithParent,
    getTip,
    downloadCurrentTip,
    listTipFiles,
    readTipFile,
  )
where

import Data.Aeson (FromJSON (..), ToJSON (..), object, withObject, (.:?), (.=))
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.Functor.Contravariant ((>$<))
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime)
import Data.UUID (UUID)
import Hasql.Decoders qualified as D
import Hasql.Encoders qualified as E
import Hasql.Session qualified as Session
import Hasql.Statement qualified as Statement
import HwflServer.BlobStore (BlobId (..), BlobStore (..))
import HwflServer.Db (Db, TenantId (..), runSession)
import HwflServer.Sandbox
  ( ArchiveEntry (..),
    listArchiveEntries,
    readArchiveFile,
  )
import System.FilePath (joinPath)
import Data.Maybe (isJust)

newtype WorkspaceId = WorkspaceId {unWorkspaceId :: UUID}
  deriving stock (Eq, Show)

newtype TipId = TipId {unTipId :: UUID}
  deriving stock (Eq, Show)

data WorkspaceRow = WorkspaceRow
  { wrId :: UUID,
    wrName :: Maybe Text,
    wrCurrentTipId :: Maybe UUID,
    wrCreatedAt :: UTCTime,
    wrUpdatedAt :: UTCTime
  }
  deriving stock (Eq, Show)

data TipRow = TipRow
  { trId :: UUID,
    trWorkspaceId :: UUID,
    trBlobId :: Text,
    trParentTipId :: Maybe UUID,
    trCreatedAt :: UTCTime
  }
  deriving stock (Eq, Show)

newtype CreateWorkspaceRequest = CreateWorkspaceRequest
  { cwrName :: Maybe Text
  }
  deriving stock (Eq, Show)

instance FromJSON CreateWorkspaceRequest where
  parseJSON = withObject "CreateWorkspaceRequest" $ \o -> do
    name <- o .:? "name"
    pure (CreateWorkspaceRequest (name >>= nonEmpty . T.strip))
    where
      nonEmpty t = if T.null t then Nothing else Just t

data SoftDeleteResponse = SoftDeleteResponse
  { sdrOk :: Bool,
    sdrId :: UUID
  }
  deriving stock (Eq, Show)

instance ToJSON SoftDeleteResponse where
  toJSON r = object ["ok" .= r.sdrOk, "id" .= show r.sdrId]

data TipResponse = TipResponse
  { tresId :: UUID,
    tresWorkspaceId :: UUID,
    tresBlobId :: Text,
    tresParentTipId :: Maybe UUID,
    tresCreatedAt :: UTCTime
  }
  deriving stock (Eq, Show)

instance ToJSON TipResponse where
  toJSON t =
    object
      [ "id" .= show t.tresId,
        "workspace_id" .= show t.tresWorkspaceId,
        "blob_id" .= t.tresBlobId,
        "parent_tip_id" .= fmap show t.tresParentTipId,
        "created_at" .= t.tresCreatedAt
      ]

tipToResponse :: TipRow -> TipResponse
tipToResponse t =
  TipResponse
    { tresId = t.trId,
      tresWorkspaceId = t.trWorkspaceId,
      tresBlobId = t.trBlobId,
      tresParentTipId = t.trParentTipId,
      tresCreatedAt = t.trCreatedAt
    }

data WorkspaceSummary = WorkspaceSummary
  { wsId :: UUID,
    wsName :: Maybe Text,
    wsCurrentTipId :: Maybe UUID,
    wsCreatedAt :: UTCTime,
    wsUpdatedAt :: UTCTime
  }
  deriving stock (Eq, Show)

instance ToJSON WorkspaceSummary where
  toJSON w =
    object
      [ "id" .= show w.wsId,
        "name" .= w.wsName,
        "current_tip_id" .= fmap show w.wsCurrentTipId,
        "created_at" .= w.wsCreatedAt,
        "updated_at" .= w.wsUpdatedAt
      ]

data TipFileEntry = TipFileEntry
  { tfePath :: Text,
    tfeKind :: Text,
    tfeSize :: Maybe Integer
  }
  deriving stock (Eq, Show)

instance ToJSON TipFileEntry where
  toJSON e =
    object $
      [ "path" .= e.tfePath,
        "kind" .= e.tfeKind
      ]
        ++ maybe [] (\s -> ["size" .= s]) e.tfeSize

data TipFilesResponse = TipFilesResponse
  { tfrTipId :: UUID,
    tfrFiles :: [TipFileEntry]
  }
  deriving stock (Eq, Show)

instance ToJSON TipFilesResponse where
  toJSON r =
    object
      [ "tip_id" .= show r.tfrTipId,
        "files" .= r.tfrFiles
      ]

data WorkspaceDetail = WorkspaceDetail
  { wdId :: UUID,
    wdName :: Maybe Text,
    wdCurrentTipId :: Maybe UUID,
    wdCurrentTip :: Maybe TipResponse,
    wdCreatedAt :: UTCTime,
    wdUpdatedAt :: UTCTime
  }
  deriving stock (Eq, Show)

instance ToJSON WorkspaceDetail where
  toJSON w =
    object
      [ "id" .= show w.wdId,
        "name" .= w.wdName,
        "current_tip_id" .= fmap show w.wdCurrentTipId,
        "current_tip" .= w.wdCurrentTip,
        "created_at" .= w.wdCreatedAt,
        "updated_at" .= w.wdUpdatedAt
      ]

data WorkspaceError
  = WorkspaceNotFound
  | TipNotFound
  | TipFileNotFound
  | NoCurrentTip
  | ValidationError Text Text
  deriving stock (Eq, Show)

createWorkspace ::
  Db ->
  TenantId ->
  CreateWorkspaceRequest ->
  IO (Either WorkspaceError WorkspaceDetail)
createWorkspace db tenant req = do
  row <-
    runSession db $
      Session.statement
        (unTenantId tenant, req.cwrName)
        insertWorkspaceStatement
  pure $
    Right
      WorkspaceDetail
        { wdId = row.wrId,
          wdName = row.wrName,
          wdCurrentTipId = Nothing,
          wdCurrentTip = Nothing,
          wdCreatedAt = row.wrCreatedAt,
          wdUpdatedAt = row.wrUpdatedAt
        }

listWorkspaces :: Db -> TenantId -> IO [WorkspaceSummary]
listWorkspaces db tenant =
  runSession db $
    Session.statement (unTenantId tenant) listWorkspacesStatement

getWorkspace :: Db -> TenantId -> UUID -> IO (Either WorkspaceError WorkspaceDetail)
getWorkspace db tenant workspaceId = do
  mRow <-
    runSession db $
      Session.statement
        (unTenantId tenant, workspaceId)
        getWorkspaceStatement
  case mRow of
    Nothing -> pure (Left WorkspaceNotFound)
    Just row -> do
      mTip <- case row.wrCurrentTipId of
        Nothing -> pure Nothing
        Just tipId ->
          runSession db $
            Session.statement
              (unTenantId tenant, workspaceId, tipId)
              getTipStatement
      pure $
        Right
          WorkspaceDetail
            { wdId = row.wrId,
              wdName = row.wrName,
              wdCurrentTipId = row.wrCurrentTipId,
              wdCurrentTip = fmap tipToResponse mTip,
              wdCreatedAt = row.wrCreatedAt,
              wdUpdatedAt = row.wrUpdatedAt
            }

softDeleteWorkspace ::
  Db ->
  TenantId ->
  UUID ->
  IO (Either WorkspaceError SoftDeleteResponse)
softDeleteWorkspace db tenant workspaceId = do
  deleted <-
    runSession db $
      Session.statement
        (unTenantId tenant, workspaceId)
        softDeleteWorkspaceStatement
  pure $
    if deleted
      then Right SoftDeleteResponse {sdrOk = True, sdrId = workspaceId}
      else Left WorkspaceNotFound

createTipFromArchive ::
  Db ->
  BlobStore ->
  TenantId ->
  UUID ->
  ByteString ->
  IO (Either WorkspaceError TipResponse)
createTipFromArchive db store tenant workspaceId archive = do
  mRow <-
    runSession db $
      Session.statement
        (unTenantId tenant, workspaceId)
        getWorkspaceStatement
  case mRow of
    Nothing -> pure (Left WorkspaceNotFound)
    Just row ->
      createTipFromArchiveWithParent
        db
        store
        tenant
        workspaceId
        row.wrCurrentTipId
        archive

-- | Insert a tip blob with an explicit parent (e.g. the tip a run started from).
-- Also advances @workspaces.current_tip_id@.
createTipFromArchiveWithParent ::
  Db ->
  BlobStore ->
  TenantId ->
  UUID ->
  Maybe UUID ->
  ByteString ->
  IO (Either WorkspaceError TipResponse)
createTipFromArchiveWithParent db store tenant workspaceId parentTipId archive = do
  owned <- workspaceOwned db tenant workspaceId
  if not owned
    then pure (Left WorkspaceNotFound)
    else
      if BS.null archive
        then pure (Left (ValidationError "empty_archive" "uploaded archive is empty"))
        else do
          blobId <- store.bsPut archive
          tip <-
            runSession db $ do
              tipRow <-
                Session.statement
                  ( unTenantId tenant,
                    workspaceId,
                    unBlobId blobId,
                    parentTipId
                  )
                  insertTipStatement
              Session.statement
                (unTenantId tenant, workspaceId, tipRow.trId)
                setCurrentTipStatement
              pure tipRow
          pure (Right (tipToResponse tip))

getTip :: Db -> TenantId -> UUID -> UUID -> IO (Either WorkspaceError TipResponse)
getTip db tenant workspaceId tipId = do
  owned <- workspaceOwned db tenant workspaceId
  if not owned
    then pure (Left WorkspaceNotFound)
    else do
      mRow <-
        runSession db $
          Session.statement
            (unTenantId tenant, workspaceId, tipId)
            getTipStatement
      pure $ case mRow of
        Nothing -> Left TipNotFound
        Just row -> Right (tipToResponse row)

downloadCurrentTip ::
  Db ->
  BlobStore ->
  TenantId ->
  UUID ->
  IO (Either WorkspaceError ByteString)
downloadCurrentTip db store tenant workspaceId = do
  mRow <-
    runSession db $
      Session.statement
        (unTenantId tenant, workspaceId)
        getWorkspaceStatement
  case mRow of
    Nothing -> pure (Left WorkspaceNotFound)
    Just row -> case row.wrCurrentTipId of
      Nothing -> pure (Left NoCurrentTip)
      Just tipId -> do
        mTip <-
          runSession db $
            Session.statement
              (unTenantId tenant, workspaceId, tipId)
              getTipStatement
        case mTip of
          Nothing -> pure (Left TipNotFound)
          Just tip -> Right <$> store.bsGet (BlobId tip.trBlobId)

listTipFiles ::
  Db ->
  BlobStore ->
  TenantId ->
  UUID ->
  UUID ->
  IO (Either WorkspaceError TipFilesResponse)
listTipFiles db store tenant workspaceId tipId = do
  result <- loadTipBlob db store tenant workspaceId tipId
  pure $ case result of
    Left err -> Left err
    Right archive -> case listArchiveEntries archive of
      Left msg -> Left (ValidationError "invalid_archive" msg)
      Right entries ->
        Right
          TipFilesResponse
            { tfrTipId = tipId,
              tfrFiles = map toTipFileEntry (reverse entries)
            }

readTipFile ::
  Db ->
  BlobStore ->
  TenantId ->
  UUID ->
  UUID ->
  [Text] ->
  IO (Either WorkspaceError ByteString)
readTipFile db store tenant workspaceId tipId pathSegments = do
  let relPath = joinPath (map T.unpack pathSegments)
  if null pathSegments
    then pure (Left (ValidationError "invalid_path" "file path is required"))
    else do
      result <- loadTipBlob db store tenant workspaceId tipId
      case result of
        Left err -> pure (Left err)
        Right archive -> case readArchiveFile archive relPath of
          Left "file not found in tip archive" -> pure (Left TipFileNotFound)
          Left "path is a directory" ->
            pure (Left (ValidationError "is_directory" "path is a directory"))
          Left "invalid path" ->
            pure (Left (ValidationError "invalid_path" "invalid path"))
          Left msg -> pure (Left (ValidationError "invalid_archive" msg))
          Right bytes -> pure (Right bytes)

loadTipBlob ::
  Db ->
  BlobStore ->
  TenantId ->
  UUID ->
  UUID ->
  IO (Either WorkspaceError ByteString)
loadTipBlob db store tenant workspaceId tipId = do
  owned <- workspaceOwned db tenant workspaceId
  if not owned
    then pure (Left WorkspaceNotFound)
    else do
      mRow <-
        runSession db $
          Session.statement
            (unTenantId tenant, workspaceId, tipId)
            getTipStatement
      case mRow of
        Nothing -> pure (Left TipNotFound)
        Just tip -> Right <$> store.bsGet (BlobId tip.trBlobId)

toTipFileEntry :: ArchiveEntry -> TipFileEntry
toTipFileEntry e =
  TipFileEntry
    { tfePath = T.pack e.aePath,
      tfeKind = e.aeKind,
      tfeSize = e.aeSize
    }

workspaceOwned :: Db -> TenantId -> UUID -> IO Bool
workspaceOwned db tenant workspaceId =
  runSession db $
    Session.statement
      (unTenantId tenant, workspaceId)
      workspaceExistsStatement

--------------------------------------------------------------------------------
-- Statements

workspaceRowDecoder :: D.Row WorkspaceRow
workspaceRowDecoder =
  WorkspaceRow
    <$> D.column (D.nonNullable D.uuid)
    <*> D.column (D.nullable D.text)
    <*> D.column (D.nullable D.uuid)
    <*> D.column (D.nonNullable D.timestamptz)
    <*> D.column (D.nonNullable D.timestamptz)

tipRowDecoder :: D.Row TipRow
tipRowDecoder =
  TipRow
    <$> D.column (D.nonNullable D.uuid)
    <*> D.column (D.nonNullable D.uuid)
    <*> D.column (D.nonNullable D.text)
    <*> D.column (D.nullable D.uuid)
    <*> D.column (D.nonNullable D.timestamptz)

insertWorkspaceStatement :: Statement.Statement (UUID, Maybe Text) WorkspaceRow
insertWorkspaceStatement =
  Statement.preparable
    "INSERT INTO workspaces (tenant_id, name) \
    \VALUES ($1, $2) \
    \RETURNING id, name, current_tip_id, created_at, updated_at"
    ( (fst >$< E.param (E.nonNullable E.uuid))
        <> (snd >$< E.param (E.nullable E.text))
    )
    (D.singleRow workspaceRowDecoder)

listWorkspacesStatement :: Statement.Statement UUID [WorkspaceSummary]
listWorkspacesStatement =
  Statement.preparable
    "SELECT id, name, current_tip_id, created_at, updated_at \
    \FROM workspaces \
    \WHERE tenant_id = $1 AND deleted_at IS NULL \
    \ORDER BY created_at DESC"
    (E.param (E.nonNullable E.uuid))
    ( D.rowList $
        WorkspaceSummary
          <$> D.column (D.nonNullable D.uuid)
          <*> D.column (D.nullable D.text)
          <*> D.column (D.nullable D.uuid)
          <*> D.column (D.nonNullable D.timestamptz)
          <*> D.column (D.nonNullable D.timestamptz)
    )

getWorkspaceStatement :: Statement.Statement (UUID, UUID) (Maybe WorkspaceRow)
getWorkspaceStatement =
  Statement.preparable
    "SELECT id, name, current_tip_id, created_at, updated_at \
    \FROM workspaces \
    \WHERE tenant_id = $1 AND id = $2 AND deleted_at IS NULL"
    ( (fst >$< E.param (E.nonNullable E.uuid))
        <> (snd >$< E.param (E.nonNullable E.uuid))
    )
    (D.rowMaybe workspaceRowDecoder)

softDeleteWorkspaceStatement :: Statement.Statement (UUID, UUID) Bool
softDeleteWorkspaceStatement =
  Statement.preparable
    "UPDATE workspaces \
    \SET deleted_at = now(), updated_at = now() \
    \WHERE tenant_id = $1 AND id = $2 AND deleted_at IS NULL \
    \RETURNING true"
    ( (fst >$< E.param (E.nonNullable E.uuid))
        <> (snd >$< E.param (E.nonNullable E.uuid))
    )
    (fmap isJust (D.rowMaybe (D.column (D.nonNullable D.bool))))

workspaceExistsStatement :: Statement.Statement (UUID, UUID) Bool
workspaceExistsStatement =
  Statement.preparable
    "SELECT EXISTS ( \
    \  SELECT 1 FROM workspaces \
    \  WHERE tenant_id = $1 AND id = $2 AND deleted_at IS NULL \
    \)"
    ( (fst >$< E.param (E.nonNullable E.uuid))
        <> (snd >$< E.param (E.nonNullable E.uuid))
    )
    (D.singleRow (D.column (D.nonNullable D.bool)))

insertTipStatement ::
  Statement.Statement
    (UUID, UUID, Text, Maybe UUID)
    TipRow
insertTipStatement =
  Statement.preparable
    "INSERT INTO workspace_tips \
    \  (tenant_id, workspace_id, blob_id, parent_tip_id) \
    \VALUES ($1, $2, $3, $4) \
    \RETURNING id, workspace_id, blob_id, parent_tip_id, created_at"
    ( ((\(a, _, _, _) -> a) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, b, _, _) -> b) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, _, c, _) -> c) >$< E.param (E.nonNullable E.text))
        <> ((\(_, _, _, d) -> d) >$< E.param (E.nullable E.uuid))
    )
    (D.singleRow tipRowDecoder)

setCurrentTipStatement :: Statement.Statement (UUID, UUID, UUID) ()
setCurrentTipStatement =
  Statement.preparable
    "UPDATE workspaces \
    \SET current_tip_id = $3, updated_at = now() \
    \WHERE tenant_id = $1 AND id = $2 AND deleted_at IS NULL"
    ( ((\(a, _, _) -> a) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, b, _) -> b) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, _, c) -> c) >$< E.param (E.nonNullable E.uuid))
    )
    D.noResult

getTipStatement :: Statement.Statement (UUID, UUID, UUID) (Maybe TipRow)
getTipStatement =
  Statement.preparable
    "SELECT id, workspace_id, blob_id, parent_tip_id, created_at \
    \FROM workspace_tips \
    \WHERE tenant_id = $1 AND workspace_id = $2 AND id = $3"
    ( ((\(a, _, _) -> a) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, b, _) -> b) >$< E.param (E.nonNullable E.uuid))
        <> ((\(_, _, c) -> c) >$< E.param (E.nonNullable E.uuid))
    )
    (D.rowMaybe tipRowDecoder)
