module HwflServer.WorkflowsSpec (spec) where

import Control.Exception (try)
import Data.ByteString.Char8 qualified as BS8
import Data.Maybe (fromMaybe)
import Data.Text qualified as T
import HwflServer.BlobStore (newFsBlobStore)
import HwflServer.Config (Config (..))
import HwflServer.Db
  ( closeDb,
    connectDb,
    defaultTenantId,
    ensureSchema,
  )
import HwflServer.Hwfl.Bridge (CheckResult (..))
import HwflServer.Workflows
  ( CreateRevisionRequest (..),
    CreateWorkflowRequest (..),
    RevisionFileEntry (..),
    RevisionFilesResponse (..),
    RevisionResponse (..),
    WorkflowDetail (..),
    WorkflowError (..),
    WorkflowSummary (..),
    checkRevision,
    createRevision,
    createWorkflow,
    getWorkflow,
    listRevisionFiles,
    listRevisions,
    readRevisionFile,
    softDeleteWorkflow,
  )
import System.Environment (lookupEnv)
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

spec :: Spec
spec = describe "workflows + revisions (Postgres)" $ do
  it "creates workflow, imports fixture revision, checks, soft-deletes" $ do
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
        withSystemTempDirectory "hwfl-workflows" $ \dir -> do
          store <- newFsBlobStore (dir <> "/blobs")
          let cfg =
                Config
                  { cfgDataRoot = dir,
                    cfgDatabaseUrl = url,
                    cfgBindHost = "127.0.0.1",
                    cfgBindPort = 0,
                    cfgAuthToken = "test",
                    cfgFixturesDir = "fixtures",
                    cfgSchemaPath = "sql/schema.sql",
                    cfgLocalImportRoots = ["fixtures"],
                    cfgSandboxIdleTtlSec = 300,
                    cfgSseHeartbeatSec = 15,
                    cfgWorkerId = "test-worker",
                    cfgModelCatalog = "model-catalog.json"
                  }
          createResult <-
            createWorkflow db tenantId (CreateWorkflowRequest "check-demo")
          case createResult of
            Left err -> expectationFailure ("create workflow: " <> show err)
            Right summary -> do
              wsName summary `shouldBe` "check-demo"
              let wid = wsId summary
              revResult <-
                createRevision
                  cfg
                  db
                  store
                  tenantId
                  wid
                  CreateRevisionRequest
                    { crrSource = "fixture",
                      crrFixtureKey = Just "check-project",
                      crrLocalPath = Nothing,
                      crrEntryPath = Nothing
                    }
              case revResult of
                Left err -> expectationFailure ("create revision: " <> show err)
                Right rev -> do
                  rresSource rev `shouldBe` "fixture"
                  rresCheckStatus rev `shouldBe` "unknown"
                  checkResult <-
                    checkRevision cfg db store tenantId wid (rresId rev)
                  case checkResult of
                    Left err -> expectationFailure ("check: " <> show err)
                    Right (CheckOk {crKind = "project"}) -> pure ()
                    Right other ->
                      expectationFailure ("expected project ok, got: " <> show other)
                  detail <- getWorkflow db tenantId wid
                  case detail of
                    Right d -> do
                      wdName d `shouldBe` "check-demo"
                      case wdLatestRevision d of
                        Just latest -> rresId latest `shouldBe` rresId rev
                        Nothing -> expectationFailure "missing latest revision"
                    Left err -> expectationFailure (show err)
                  revs <- listRevisions db tenantId wid
                  case revs of
                    Right [one] -> rresId one `shouldBe` rresId rev
                    Right xs ->
                      expectationFailure ("expected 1 revision, got " <> show (length xs))
                    Left err -> expectationFailure (show err)

                  listed <-
                    listRevisionFiles db store tenantId wid (rresId rev)
                  case listed of
                    Left err -> expectationFailure (show err)
                    Right RevisionFilesResponse {rfrFiles, rfrEntryPath} -> do
                      rfrEntryPath `shouldBe` Nothing
                      map rfePath rfrFiles
                        `shouldContain` ["project.json"]
                      map rfePath rfrFiles
                        `shouldContain` ["workflows/main.md"]
                      readBack <-
                        readRevisionFile
                          db
                          store
                          tenantId
                          wid
                          (rresId rev)
                          ["project.json"]
                      case readBack of
                        Right contents ->
                          BS8.isInfixOf "\"name\"" contents `shouldBe` True
                        Left err -> expectationFailure (show err)
                      missing <-
                        readRevisionFile
                          db
                          store
                          tenantId
                          wid
                          (rresId rev)
                          ["missing.txt"]
                      missing `shouldBe` Left RevisionFileNotFound
                      traversal <-
                        readRevisionFile
                          db
                          store
                          tenantId
                          wid
                          (rresId rev)
                          ["..", "etc", "passwd"]
                      case traversal of
                        Left (ValidationError "invalid_path" _) -> pure ()
                        other ->
                          expectationFailure
                            ("expected invalid_path, got: " <> show other)

                  del <- softDeleteWorkflow db tenantId wid
                  case del of
                    Right _ -> pure ()
                    Left err -> expectationFailure (show err)
                  gone <- getWorkflow db tenantId wid
                  gone `shouldBe` Left WorkflowNotFound
        closeDb db

  it "rejects local_path outside allowlist" $ do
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
        withSystemTempDirectory "hwfl-workflows-deny" $ \dir -> do
          store <- newFsBlobStore (dir <> "/blobs")
          let cfg =
                Config
                  { cfgDataRoot = dir,
                    cfgDatabaseUrl = url,
                    cfgBindHost = "127.0.0.1",
                    cfgBindPort = 0,
                    cfgAuthToken = "test",
                    cfgFixturesDir = "fixtures",
                    cfgSchemaPath = "sql/schema.sql",
                    cfgLocalImportRoots = ["fixtures"],
                    cfgSandboxIdleTtlSec = 300,
                    cfgSseHeartbeatSec = 15,
                    cfgWorkerId = "test-worker",
                    cfgModelCatalog = "model-catalog.json"
                  }
          Right summary <-
            createWorkflow db tenantId (CreateWorkflowRequest "deny-path")
          result <-
            createRevision
              cfg
              db
              store
              tenantId
              (wsId summary)
              CreateRevisionRequest
                { crrSource = "local_path",
                  crrFixtureKey = Nothing,
                  crrLocalPath = Just "/tmp",
                  crrEntryPath = Nothing
                }
          case result of
            Left (ValidationError "path_not_allowlisted" _) -> pure ()
            other -> expectationFailure ("expected allowlist error, got: " <> show other)
          _ <- softDeleteWorkflow db tenantId (wsId summary)
          pure ()
        closeDb db
