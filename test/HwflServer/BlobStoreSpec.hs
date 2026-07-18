module HwflServer.BlobStoreSpec (spec) where

import Data.ByteString.Char8 qualified as BS8
import HwflServer.BlobStore
  ( BlobId (..),
    BlobStore (..),
    newFsBlobStore,
  )
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

spec :: Spec
spec = describe "FsBlobStore" $ do
  it "round-trips content-addressed archives" $
    withSystemTempDirectory "hwfl-blobs" $ \dir -> do
      store <- newFsBlobStore dir
      let payload = BS8.pack "hello-blob"
      blobId <- store.bsPut payload
      unBlobId blobId `shouldNotBe` ""
      got <- store.bsGet blobId
      got `shouldBe` payload
      store.bsExists blobId `shouldReturn` True
      blobId2 <- store.bsPut payload
      blobId2 `shouldBe` blobId

  it "reports missing blobs" $
    withSystemTempDirectory "hwfl-blobs-missing" $ \dir -> do
      store <- newFsBlobStore dir
      store.bsExists (BlobId "00deadbeef") `shouldReturn` False
