module HwflServer.WorkspacesSpec (spec) where

import Control.Exception (try)
import Data.ByteString qualified as BS
import Data.Maybe (fromMaybe)
import Data.Text qualified as T
import HwflServer.BlobStore (newFsBlobStore)
import HwflServer.Db
  ( closeDb,
    connectDb,
    defaultTenantId,
    ensureSchema,
  )
import HwflServer.Sandbox (packDirectory)
import HwflServer.Workspaces
  ( CreateWorkspaceRequest (..),
    TipFileEntry (..),
    TipFilesResponse (..),
    TipResponse (..),
    WorkspaceDetail (..),
    WorkspaceError (..),
    WorkspaceSummary (..),
    createTipFromArchive,
    createWorkspace,
    downloadCurrentTip,
    getTip,
    getWorkspace,
    listTipFiles,
    listWorkspaces,
    readTipFile,
    softDeleteWorkspace,
  )
import System.Directory (createDirectoryIfMissing)
import System.Environment (lookupEnv)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

spec :: Spec
spec = describe "workspaces + tips (Postgres)" $ do
  it "creates workspace, uploads tip, downloads, soft-deletes" $ do
    mUrl <- lookupEnv "HWFL_SERVER_DATABASE_URL"
    let url =
          T.pack $
            fromMaybe
              "postgres://hwfl:hwfl@localhost:5433/hwfl_server"
              mUrl
    connected <- try @IOError (connectDb url)
    case connected of
      Left _ ->
        pendingWith "Postgres not reachable; start docker compose"
      Right db -> do
        ensureSchema db "sql/schema.sql"
        tenantId <- defaultTenantId db
        withSystemTempDirectory "hwfl-workspaces" $ \dir -> do
          store <- newFsBlobStore (dir </> "blobs")
          createResult <-
            createWorkspace
              db
              tenantId
              (CreateWorkspaceRequest (Just "sandbox-a"))
          case createResult of
            Left err -> expectationFailure ("create workspace: " <> show err)
            Right ws -> do
              wdName ws `shouldBe` Just "sandbox-a"
              wdCurrentTipId ws `shouldBe` Nothing
              let wid = wdId ws

              downloadEmpty <- downloadCurrentTip db store tenantId wid
              downloadEmpty `shouldBe` Left NoCurrentTip

              let filesDir = dir </> "tip-files"
              createDirectoryIfMissing True filesDir
              BS.writeFile (filesDir </> "hello.txt") "hello workspace"
              archive <- packDirectory filesDir

              tipResult <- createTipFromArchive db store tenantId wid archive
              case tipResult of
                Left err -> expectationFailure ("create tip: " <> show err)
                Right tip1 -> do
                  tresWorkspaceId tip1 `shouldBe` wid
                  tresParentTipId tip1 `shouldBe` Nothing

                  detail <- getWorkspace db tenantId wid
                  case detail of
                    Left err -> expectationFailure (show err)
                    Right d -> do
                      wdCurrentTipId d `shouldBe` Just (tresId tip1)
                      case wdCurrentTip d of
                        Just current -> tresId current `shouldBe` tresId tip1
                        Nothing -> expectationFailure "missing current tip"

                  got <- getTip db tenantId wid (tresId tip1)
                  case got of
                    Right t -> tresBlobId t `shouldBe` tresBlobId tip1
                    Left err -> expectationFailure (show err)

                  downloaded <- downloadCurrentTip db store tenantId wid
                  case downloaded of
                    Right bytes -> bytes `shouldBe` archive
                    Left err -> expectationFailure (show err)

                  listed <- listTipFiles db store tenantId wid (tresId tip1)
                  case listed of
                    Left err -> expectationFailure (show err)
                    Right TipFilesResponse {tfrFiles} -> do
                      map tfePath tfrFiles `shouldContain` ["hello.txt"]
                      readBack <-
                        readTipFile
                          db
                          store
                          tenantId
                          wid
                          (tresId tip1)
                          ["hello.txt"]
                      case readBack of
                        Right contents -> contents `shouldBe` "hello workspace"
                        Left err -> expectationFailure (show err)
                      missing <-
                        readTipFile
                          db
                          store
                          tenantId
                          wid
                          (tresId tip1)
                          ["missing.txt"]
                      missing `shouldBe` Left TipFileNotFound

                  listedWs <- listWorkspaces db tenantId
                  any (\w -> w.wsId == wid) listedWs `shouldBe` True

                  -- Second tip parents the first and becomes current.
                  let filesDir2 = dir </> "tip-files-2"
                  createDirectoryIfMissing True filesDir2
                  BS.writeFile (filesDir2 </> "hello.txt") "hello again"
                  archive2 <- packDirectory filesDir2
                  tip2Result <- createTipFromArchive db store tenantId wid archive2
                  case tip2Result of
                    Left err -> expectationFailure ("create tip2: " <> show err)
                    Right tip2 -> do
                      tresParentTipId tip2 `shouldBe` Just (tresId tip1)
                      detail2 <- getWorkspace db tenantId wid
                      case detail2 of
                        Right d2 -> wdCurrentTipId d2 `shouldBe` Just (tresId tip2)
                        Left err -> expectationFailure (show err)

                  emptyTip <- createTipFromArchive db store tenantId wid BS.empty
                  case emptyTip of
                    Left (ValidationError "empty_archive" _) -> pure ()
                    other ->
                      expectationFailure ("expected empty_archive, got: " <> show other)

                  del <- softDeleteWorkspace db tenantId wid
                  case del of
                    Right _ -> pure ()
                    Left err -> expectationFailure (show err)
                  gone <- getWorkspace db tenantId wid
                  gone `shouldBe` Left WorkspaceNotFound
        closeDb db
