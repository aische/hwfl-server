-- | Content-addressed blob storage. MVP backend is the local filesystem.
module HwflServer.BlobStore
  ( BlobId (..),
    BlobStore (..),
    FsBlobStore (..),
    newFsBlobStore,
    putArchive,
    getArchive,
    blobExists,
    deleteBlob,
  )
where

import Control.Monad (unless, when)
import Crypto.Hash.SHA256 qualified as SHA256
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Base16 qualified as B16
import Data.ByteString.Char8 qualified as BS8
import Data.Text (Text)
import Data.Text.Encoding qualified as TE
import System.Directory
  ( createDirectoryIfMissing,
    doesFileExist,
    removeFile,
  )
import System.FilePath (takeDirectory, (</>))

newtype BlobId = BlobId {unBlobId :: Text}
  deriving stock (Eq, Ord, Show)

-- | Opaque store operations used by the control plane.
data BlobStore = BlobStore
  { bsPut :: ByteString -> IO BlobId,
    bsGet :: BlobId -> IO ByteString,
    bsExists :: BlobId -> IO Bool,
    bsDelete :: BlobId -> IO ()
  }

newtype FsBlobStore = FsBlobStore {fbsRoot :: FilePath}

newFsBlobStore :: FilePath -> IO BlobStore
newFsBlobStore root = do
  createDirectoryIfMissing True root
  let store = FsBlobStore root
  pure
    BlobStore
      { bsPut = putArchive store,
        bsGet = getArchive store,
        bsExists = blobExists store,
        bsDelete = deleteBlob store
      }

putArchive :: FsBlobStore -> ByteString -> IO BlobId
putArchive store bytes = do
  let blobId = hashBlob bytes
      path = blobPath store blobId
  createDirectoryIfMissing True (takeDirectory path)
  exists <- doesFileExist path
  unless exists $ BS.writeFile path bytes
  pure blobId

getArchive :: FsBlobStore -> BlobId -> IO ByteString
getArchive store blobId = do
  let path = blobPath store blobId
  exists <- doesFileExist path
  if exists
    then BS.readFile path
    else fail ("blob not found: " <> show (unBlobId blobId))

blobExists :: FsBlobStore -> BlobId -> IO Bool
blobExists store blobId = doesFileExist (blobPath store blobId)

deleteBlob :: FsBlobStore -> BlobId -> IO ()
deleteBlob store blobId = do
  let path = blobPath store blobId
  exists <- doesFileExist path
  when exists $ removeFile path

hashBlob :: ByteString -> BlobId
hashBlob =
  BlobId . TE.decodeUtf8 . B16.encode . SHA256.hash

-- | Layout: @{root}/{ab}/{cd}/{fullhash}@
blobPath :: FsBlobStore -> BlobId -> FilePath
blobPath store (BlobId bid) =
  let hash = TE.encodeUtf8 bid
      ab = BS8.unpack (BS.take 2 hash)
      cd = BS8.unpack (BS.take 2 (BS.drop 2 hash))
   in fbsRoot store </> ab </> cd </> BS8.unpack hash
