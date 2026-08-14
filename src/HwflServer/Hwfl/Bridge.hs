-- | Thin bridge from control-plane paths to Hwfl.Driver.
module HwflServer.Hwfl.Bridge
  ( CheckResult (..),
    CheckSummary (..),
    CheckErrorBody (..),
    checkProjectPath,
    inputsFromJson,
    resolveModelCatalog,
    resolveProvider,
    validateProviderName,
    runDriver,
    resumeDriver,
    stepDriver,
    approveDriver,
    chooseDriver,
    replyDriver,
    extendDriver,
    outcomeStatus,
    outcomeConfirm,
    outcomePauseFields,
    outcomeSummary,
    outcomeHwflRunId,
    outcomeError,
    showDriver,
    readMetaJson,
    readSpansJson,
    readRedactedSnapshotJson,
    parseShowMode,
  )
where

import Data.Aeson (ToJSON (..), object, (.=))
import Data.Aeson qualified as Aeson
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KM
import Data.Map.Strict qualified as Map
import Data.Maybe (catMaybes)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Hwfl.Ast.Name (Ident (..))
import Hwfl.Check.Project (CheckProjectResult (..))
import Hwfl.Driver
  ( DriverCheckOk (..),
    DriverError (..),
    DriverRunRequest (..),
    RunMeta (..),
    RunOutcome (..),
    ShowMode (..),
    ShowOptions (..),
    SpanFilter (..),
    SpanRecord (..),
    defaultDriverRunRequest,
    driverApprove,
    driverCheck,
    driverChoose,
    driverExtendAgent,
    driverReadMeta,
    driverReadSnapshot,
    driverReadSpans,
    driverReply,
    driverResume,
    driverRun,
    driverShow,
    driverStep,
    renderDriverError,
    runRef,
    storeRunId,
  )
import Hwfl.Eval.Value (Value)
import Hwfl.Json.Encode (jsonToValue, valueToAeson)
import Hwfl.Llm.Mock (mockProvider, mockProviderWith)
import Hwfl.Llm.Provider (LlmProvider)
import Hwfl.Llm.Simple (mkSimpleProvider)
import Hwfl.Llm.Types
  ( ChatRequest (..),
    FinishReason (..),
    ProviderResult (..),
    TokenUsage (..),
    ToolCall (..),
    ToolSpec (..),
    Turn (..),
  )
import Hwfl.Obs.Observer (Observer)
import Hwfl.Obs.Redact (redactJson)
import Hwfl.Obs.Span (spanKindText, spanStatusText)
import Hwfl.Runtime.Error (renderRuntimeError)
import Hwfl.Runtime.Eval (StepMode (..))
import Hwfl.Runtime.Machine
  ( AgentExhaustedRequest (..),
    AskRequest (..),
    ChoiceRequest (..),
    ConfirmRequest (..),
    MachineStatus (..),
    PauseReason (..),
  )
import Hwfl.Runtime.Snapshot (snapshotToJson)
import Hwfl.SkillCatalog (SkillCatalog (..))
import System.Directory (doesFileExist)
import System.FilePath ((</>))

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
  Aeson.Object o -> traverse decodeField (KM.toList o)
  _ -> Left "inputs must be a JSON object"
  where
    decodeField (k, v) = (Ident (Key.toText k),) <$> jsonToValue v

-- | Reject unknown provider names before materializing a sandbox.
validateProviderName :: Text -> Either Text ()
validateProviderName name =
  case T.toLower name of
    "mock" -> Right ()
    "mock-agent" -> Right ()
    "simple" -> Right ()
    other ->
      Left
        ( "unsupported provider: "
            <> other
            <> " (supported: mock, mock-agent, simple)"
        )

-- | Prefer @projectDir/model-catalog.json@ when present; otherwise the
-- server-global catalog path.
resolveModelCatalog :: FilePath -> FilePath -> IO FilePath
resolveModelCatalog globalCatalog projectDir = do
  let local = projectDir </> "model-catalog.json"
  exists <- doesFileExist local
  pure $ if exists then local else globalCatalog

-- | Build a provider. @catalogPath@ is the resolved model catalog file
-- (revision-local override or server global). @dump@ enables llm-simple
-- request/response JSON under @./dumps@ (process cwd).
resolveProvider :: FilePath -> Bool -> Text -> IO (Either Text LlmProvider)
resolveProvider catalogPath dump name =
  case T.toLower name of
    "mock" -> pure (Right mockProvider)
    "mock-agent" -> pure (Right mockAgentLoopProvider)
    "simple" -> mkSimpleProvider dump catalogPath
    other ->
      pure $
        Left
          ( "unsupported provider: "
              <> other
              <> " (supported: mock, mock-agent, simple)"
          )

-- | Like 'mockProvider', but the first model round issues a tool call when
-- tools are advertised so @max_rounds@ exhaustion is reachable in tests.
-- After a tool result is present, it stops with a short text reply.
mockAgentLoopProvider :: LlmProvider
mockAgentLoopProvider = mockProviderWith agentLoopReply

agentLoopReply :: ChatRequest -> Either a ProviderResult
agentLoopReply req =
  case req.chatTools of
    tool : _
      | not (any isToolTurn req.chatTurns) ->
          Right
            ProviderResult
              { prContent = "need tool",
                prToolCalls =
                  [ ToolCall
                      "c1"
                      tool.tsName
                      (toolArgs tool.tsName)
                  ],
                prUsage = Just (TokenUsage 1 1),
                prFinishReason = FinishToolCalls
              }
    _ ->
      Right
        ProviderResult
          { prContent = "done after extend",
            prToolCalls = [],
            prUsage = Just (TokenUsage 1 1),
            prFinishReason = FinishStop
          }
  where
    isToolTurn = \case
      TurnTool _ -> True
      _ -> False
    toolArgs name
      | name == "fs_read" = object ["path" .= ("note.txt" :: Text)]
      | otherwise = object []

runDriver ::
  FilePath ->
  FilePath ->
  [(Ident, Value)] ->
  LlmProvider ->
  FilePath ->
  Bool ->
  Bool ->
  StepMode ->
  Maybe Text ->
  Observer ->
  IO (Either DriverError RunOutcome)
runDriver target workspace inputs provider catalogPath skipCheck cost mode mRunId observer =
  driverRun
    (defaultDriverRunRequest target workspace provider)
      { drrInputs = inputs,
        drrSkipCheck = skipCheck,
        drrCost = cost,
        drrMode = mode,
        drrModelCatalog = catalogPath,
        drrObserver = observer,
        drrRunId = mRunId
      }

resumeDriver :: FilePath -> Text -> LlmProvider -> FilePath -> Observer -> IO RunOutcome
resumeDriver = driverResume

stepDriver :: FilePath -> Text -> LlmProvider -> FilePath -> Observer -> IO RunOutcome
stepDriver = driverStep

approveDriver :: FilePath -> Text -> Bool -> LlmProvider -> FilePath -> Observer -> IO RunOutcome
approveDriver = driverApprove

chooseDriver :: FilePath -> Text -> Text -> LlmProvider -> FilePath -> Observer -> IO RunOutcome
chooseDriver = driverChoose

replyDriver :: FilePath -> Text -> Text -> LlmProvider -> FilePath -> Observer -> IO RunOutcome
replyDriver = driverReply

extendDriver :: FilePath -> Text -> Int -> LlmProvider -> FilePath -> Observer -> IO RunOutcome
extendDriver = driverExtendAgent

outcomeStatus :: RunOutcome -> Text
outcomeStatus = \case
  OutcomeCompleted {} -> "completed"
  OutcomeFailed {} -> "failed"
  OutcomePaused status _ _ _ -> machineStatusText status

-- | Confirm title/detail only (legacy helper). Prefer 'outcomePauseFields'.
outcomeConfirm :: RunOutcome -> (Maybe Text, Maybe Text)
outcomeConfirm outcome =
  let (title, detail, _) = outcomePauseFields outcome
   in (title, detail)

-- | Gate fields for cold GET / HTTP 202: title/detail reuse confirm_* columns;
-- choice options are separate. Ask prompt maps to title.
outcomePauseFields :: RunOutcome -> (Maybe Text, Maybe Text, Maybe [Text])
outcomePauseFields = \case
  OutcomePaused (MsPaused (PauseAwaitingConfirm c)) _ _ _ ->
    (Just c.crTitle, Just c.crDetail, Nothing)
  OutcomePaused (MsPaused (PauseAwaitingChoice c)) _ _ _ ->
    (Just c.chTitle, Just c.chDetail, Just c.chOptions)
  OutcomePaused (MsPaused (PauseAwaitingAsk a)) _ _ _ ->
    (Just a.askPrompt, Just a.askDetail, Nothing)
  OutcomePaused (MsPaused (PauseAwaitingAgent r)) _ _ _ ->
    ( Just ("agent exhausted " <> T.pack (show r.aerRoundsUsed) <> " rounds"),
      Just ("Suggested: extend by " <> T.pack (show r.aerSuggestedExtra) <> " rounds"),
      Nothing
    )
  _ -> (Nothing, Nothing, Nothing)

outcomeSummary :: RunOutcome -> Maybe Aeson.Value
outcomeSummary = \case
  OutcomeCompleted val _ _ ->
    Just $ either (\err -> object ["error" .= err]) id (valueToAeson val)
  OutcomeFailed err _ _ ->
    Just (object ["error" .= renderRuntimeError err])
  OutcomePaused (MsPaused (PauseAwaitingAgent r)) msg _ _ ->
    Just $
      object
        [ "message" .= msg,
          "rounds_used" .= r.aerRoundsUsed,
          "rounds_budget" .= r.aerRoundsBudget,
          "suggested_extra" .= r.aerSuggestedExtra
        ]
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
  MsPaused (PauseAwaitingChoice _) -> "awaiting_choice"
  MsPaused (PauseAwaitingAsk _) -> "awaiting_input"
  MsPaused (PauseAwaitingAgent _) -> "awaiting_extend"
  MsDraining -> "running"

parseShowMode :: Maybe Text -> Either Text ShowMode
parseShowMode = \case
  Nothing -> Right ShowSummary
  Just "summary" -> Right ShowSummary
  Just "tree" -> Right ShowTree
  Just "spans" -> Right ShowSpans
  Just "snapshot" -> Right ShowSnapshot
  Just other ->
    Left ("mode must be summary, tree, spans, or snapshot; got: " <> other)

showDriver :: FilePath -> Text -> ShowMode -> Maybe Text -> IO (Either Text Text)
showDriver workspace hwflRunId mode mFilter =
  driverShow
    ShowOptions
      { soWorkspace = workspace,
        soRunId = hwflRunId,
        soMode = mode,
        soFilter = mFilter
      }

readMetaJson :: FilePath -> Text -> IO (Maybe Aeson.Value)
readMetaJson workspace hwflRunId = do
  mMeta <- driverReadMeta (runRef workspace hwflRunId)
  pure (fmap runMetaToJson mMeta)

readSpansJson :: FilePath -> Text -> SpanFilter -> IO Aeson.Value
readSpansJson workspace hwflRunId filt = do
  records <- driverReadSpans (runRef workspace hwflRunId) filt
  pure (toJSON (map spanRecordToJson records))

readRedactedSnapshotJson :: FilePath -> Text -> IO (Maybe Aeson.Value)
readRedactedSnapshotJson workspace hwflRunId = do
  mSnap <- driverReadSnapshot (runRef workspace hwflRunId)
  pure $ fmap (redactJson . snapshotToJson) mSnap

runMetaToJson :: RunMeta -> Aeson.Value
runMetaToJson m =
  object
    [ "run_id" .= m.rmRunId,
      "project_hash" .= m.rmProjectHash,
      "entry" .= m.rmEntry,
      "started_at" .= m.rmStartedAt,
      "status" .= m.rmStatus
    ]

spanRecordToJson :: SpanRecord -> Aeson.Value
spanRecordToJson r =
  object $
    catMaybes
      [ Just ("op" .= r.srOp),
        Just ("id" .= r.srId),
        fmap ("parent_id" .=) r.srParentId,
        fmap ("name" .=) r.srName,
        fmap (("kind" .=) . spanKindText) r.srKind,
        fmap ("t_start" .=) r.srTStart,
        fmap ("t_end" .=) r.srTEnd,
        fmap (("status" .=) . spanStatusText) r.srStatus,
        Just ("attrs" .= r.srAttrs),
        fmap ("snapshot_seq" .=) r.srSnapshotSeq
      ]
