module HwflServer.BridgeSpec (spec) where

import Data.UUID (nil)
import HwflServer.BlobStore (BlobId (..), newFsBlobStore)
import HwflServer.Db (TenantId (..))
import HwflServer.Hwfl.Bridge (CheckResult (..), checkProjectPath)
import HwflServer.Sandbox (materializeFixture)
import System.Directory (doesDirectoryExist)
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

spec :: Spec
spec = describe "fixture → driverCheck bridge" $ do
  it "materializes check-project and passes driverCheck" $ do
    fixtureOk <- doesDirectoryExist "fixtures/check-project"
    fixtureOk `shouldBe` True
    withSystemTempDirectory "hwfl-bridge" $ \dir -> do
      store <- newFsBlobStore (dir <> "/blobs")
      (blobId, projectDir) <-
        materializeFixture
          dir
          store
          (TenantId nil)
          "fixtures/check-project"
      unBlobId blobId `shouldNotBe` ""
      result <- checkProjectPath projectDir
      case result of
        CheckOk {crKind = "project"} -> pure ()
        other -> expectationFailure ("expected project ok, got: " <> show other)
