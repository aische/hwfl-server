module Spec (main) where

import HwflServer.BlobStoreSpec qualified
import HwflServer.BridgeSpec qualified
import HwflServer.RunsSpec qualified
import HwflServer.WorkflowsSpec qualified
import HwflServer.WorkspacesSpec qualified
import Test.Hspec

main :: IO ()
main = hspec $ do
  HwflServer.BlobStoreSpec.spec
  HwflServer.BridgeSpec.spec
  HwflServer.WorkflowsSpec.spec
  HwflServer.WorkspacesSpec.spec
  HwflServer.RunsSpec.spec
