-- | Thin bridge from control-plane paths to Hwfl.Driver.
module HwflServer.Hwfl.Bridge
  ( CheckResult (..),
    CheckSummary (..),
    CheckErrorBody (..),
    checkProjectPath,
    inputsFromJson,
    resolveProvider,
    runDriver,
    resumeDriver,
    approveDriver,
    outcomeStatus,
    outcomeConfirm,
    outcomeSummary,
    outcomeHwflRunId,
    outcomeError,
  )
where

import Data.Aeson (ToJSON (..), object, (.=))
import Data.Aeson qualified as Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.Map.Strict qualified as Map
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Hwfl.Ast.Name (Ident (..))
import Hwfl.Check.Project (CheckProjectResult (..))
import Hwfl.Driver
  ( DriverCheckOk (..),
    DriverError (..),
    DriverRunRequest (..),
    RunOutcome (..),
    defaultDriverRunRequest,
    driverApprove,
    driverCheck,
    driverResume,
    driverRun,
    noopObserver,
    renderDriverError,
    storeRunId,
  )
import Hwfl.Eval.Value (Value)
import Hwfl.Json.Encode (jsonToValue, valueToAeson)
import Hwfl.Llm.Mock (mockProvider)
import Hwfl.Llm.Provider (LlmProvider)
import Hwfl.Runtime.Error (renderRuntimeError)
import Hwfl.Runtime.Eval (StepMode (..))
import Hwfl.Runtime.Machine (ConfirmRequest (..), MachineStatus (..), PauseReason (..))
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

-- | Convert a JSON object (run inputs) to hwfl @[(Ident, Value)]@.
inputsFromJson :: Aeson.Value -> Either Text [(Ident, Value)]
inputsFromJson = \case
  Aeson.Null -> Right []
  Aeson.Object o ->
    Right [(Ident (Key.toText k), jsonToValue v) | (k, v) <- KM.toList o]
  _ -> Left "inputs must be a JSON object"

-- | Phase 1: only the offline mock provider.
resolveProvider :: Text -> Either Text LlmProvider
resolveProvider name =
  case T.toLower name of
    "mock" -> Right mockProvider
    other -> Left ("unsupported provider: " <> other <> " (phase 1 supports mock only)")

runDriver ::
  FilePath ->
  FilePath ->
  [(Ident, Value)] ->
  LlmProvider ->
  Bool ->
  Bool ->
  StepMode ->
  Maybe Text ->
  IO (Either DriverError RunOutcome)
runDriver target workspace inputs provider skipCheck cost mode mRunId =
  driverRun
    (defaultDriverRunRequest target workspace provider)
      { drrInputs = inputs,
        drrSkipCheck = skipCheck,
        drrCost = cost,
        drrMode = mode,
        drrObserver = noopObserver,
        drrRunId = mRunId
      }

resumeDriver :: FilePath -> Text -> LlmProvider -> IO RunOutcome
resumeDriver workspace hwflRunId provider =
  driverResume workspace hwflRunId provider "model-catalog.json" noopObserver

approveDriver :: FilePath -> Text -> Bool -> LlmProvider -> IO RunOutcome
approveDriver workspace hwflRunId yes provider =
  driverApprove workspace hwflRunId yes provider "model-catalog.json" noopObserver

outcomeStatus :: RunOutcome -> Text
outcomeStatus = \case
  OutcomeCompleted {} -> "completed"
  OutcomeFailed {} -> "failed"
  OutcomePaused status _ _ _ -> machineStatusText status

outcomeConfirm :: RunOutcome -> (Maybe Text, Maybe Text)
outcomeConfirm = \case
  OutcomePaused (MsPaused (PauseAwaitingConfirm c)) _ _ _ ->
    (Just c.crTitle, Just c.crDetail)
  _ -> (Nothing, Nothing)

outcomeSummary :: RunOutcome -> Maybe Aeson.Value
outcomeSummary = \case
  OutcomeCompleted val _ _ -> Just (valueToAeson val)
  OutcomeFailed err _ _ ->
    Just (object ["error" .= renderRuntimeError err])
  OutcomePaused _ msg _ _ -> Just (object ["message" .= msg])

outcomeHwflRunId :: RunOutcome -> Text
outcomeHwflRunId = \case
  OutcomeCompleted _ store _ -> storeRunId store
  OutcomeFailed _ store _ -> storeRunId store
  OutcomePaused _ _ store _ -> storeRunId store

outcomeError :: RunOutcome -> Maybe (Text, Text)
outcomeError = \case
  OutcomeFailed err _ _ -> Just ("run_failed", renderRuntimeError err)
  _ -> Nothing

machineStatusText :: MachineStatus -> Text
machineStatusText = \case
  MsRunning -> "running"
  MsCompleted -> "completed"
  MsFailed -> "failed"
  MsPaused PauseExplicit -> "paused"
  MsPaused PauseCrashRecovery -> "paused"
  MsPaused (PauseAwaitingConfirm _) -> "awaiting_confirm"
  MsDraining -> "running"
