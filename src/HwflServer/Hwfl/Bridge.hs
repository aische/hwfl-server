-- | Thin bridge from control-plane paths to Hwfl.Driver.
module HwflServer.Hwfl.Bridge
  ( CheckResult (..),
    CheckSummary (..),
    CheckErrorBody (..),
    checkProjectPath,
  )
where

import Data.Aeson (ToJSON (..), object, (.=))
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Hwfl.Check.Project (CheckProjectResult (..))
import Hwfl.Driver
  ( DriverCheckOk (..),
    driverCheck,
    renderDriverError,
  )
import Hwfl.SkillCatalog (SkillCatalog (..))

data CheckSummary = CheckSummary
  { csModules :: Int,
    csSkills :: Int
  }
  deriving stock (Eq, Show)

instance ToJSON CheckSummary where
  toJSON s =
    object
      [ "modules" .= s.csModules,
        "skills" .= s.csSkills
      ]

data CheckErrorBody = CheckErrorBody
  { ceCode :: Text,
    ceMessage :: Text
  }
  deriving stock (Eq, Show)

instance ToJSON CheckErrorBody where
  toJSON e =
    object
      [ "code" .= e.ceCode,
        "message" .= e.ceMessage
      ]

data CheckResult
  = CheckOk
      { crKind :: Text,
        crSummary :: CheckSummary
      }
  | CheckFailed
      { crError :: CheckErrorBody
      }
  deriving stock (Eq, Show)

instance ToJSON CheckResult where
  toJSON = \case
    CheckOk kind summary ->
      object
        [ "ok" .= True,
          "kind" .= kind,
          "summary" .= summary
        ]
    CheckFailed err ->
      object
        [ "ok" .= False,
          "error" .= err
        ]

checkProjectPath :: FilePath -> IO CheckResult
checkProjectPath path = do
  result <- driverCheck path
  pure $ case result of
    Left err ->
      CheckFailed
        CheckErrorBody
          { ceCode = "check_failed",
            ceMessage = renderDriverError err
          }
    Right CheckOkModule ->
      CheckOk
        { crKind = "module",
          crSummary = CheckSummary 1 0
        }
    Right (CheckOkProject ok) ->
      CheckOk
        { crKind = "project",
          crSummary =
            CheckSummary
              { csModules = Set.size ok.cprChecked,
                csSkills = Map.size ok.cprSkillCatalog.scEntries
              }
        }
