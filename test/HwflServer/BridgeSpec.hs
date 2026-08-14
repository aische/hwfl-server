module HwflServer.BridgeSpec (spec) where

import Data.Aeson (Value (..), object, (.=))
import Data.Either (isLeft, isRight)
import Data.UUID (nil)
import HwflServer.BlobStore (BlobId (..), newFsBlobStore)
import HwflServer.Db (TenantId (..))
import HwflServer.Hwfl.Bridge
  ( CheckResult (..),
    checkProjectPath,
    inputsFromJson,
  )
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

  it "typechecks the run-extend fixture" $ do
    fixtureOk <- doesDirectoryExist "fixtures/run-extend"
    fixtureOk `shouldBe` True
    withSystemTempDirectory "hwfl-bridge-extend" $ \dir -> do
      store <- newFsBlobStore (dir <> "/blobs")
      (_blobId, projectDir) <-
        materializeFixture
          dir
          store
          (TenantId nil)
          "fixtures/run-extend"
      result <- checkProjectPath projectDir
      case result of
        CheckOk {crKind = "project"} -> pure ()
        other -> expectationFailure ("expected project ok, got: " <> show other)

  it "decodes a JSON object of run inputs" $
    inputsFromJson (object ["n" .= (3 :: Int), "path" .= ("README.md" :: String)])
      `shouldSatisfy` isRight

  it "rejects non-object run inputs" $
    inputsFromJson (String "nope") `shouldSatisfy` isLeft
