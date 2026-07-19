{-# OPTIONS_GHC -Wno-unused-top-binds #-}

-- | Fan-out of hwfl Observer events to SSE subscribers (STM broadcast).
module HwflServer.Hwfl.ObserverBus
  ( ObserverBus,
    LiveEvent (..),
    newObserverBus,
    subscribe,
    publish,
    busObserver,
    encodeLiveEvent,
    formatSseFrame,
    heartbeatFrame,
  )
where

import Control.Concurrent.STM
  ( TChan,
    TVar,
    atomically,
    dupTChan,
    newBroadcastTChan,
    newTVarIO,
    readTVar,
    writeTChan,
    writeTVar,
  )
import Data.Aeson (ToJSON (..), encode, object, (.=))
import Data.Aeson qualified as Aeson
import Data.ByteString.Lazy qualified as LBS
import Data.Foldable (for_)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Time (UTCTime, getCurrentTime)
import Data.UUID (UUID)
import Hwfl.Driver
  ( FinishedInfo (..),
    ObsEvent (..),
    Observer,
    PauseInfo (..),
    SpanCloseInfo (..),
    SpanOpenInfo (..),
  )
import Hwfl.Obs.Span (spanKindText, spanStatusText)

newtype ObserverBus = ObserverBus
  { unObserverBus :: TVar (Map UUID (TChan LiveEvent))
  }

data LiveEvent = LiveEvent
  { leType :: Text,
    leAt :: UTCTime,
    leRunId :: UUID,
    leHwflRunId :: Text,
    lePayload :: Aeson.Value
  }
  deriving stock (Eq, Show)

instance ToJSON LiveEvent where
  toJSON e =
    object
      [ "type" .= e.leType,
        "at" .= e.leAt,
        "run_id" .= show e.leRunId,
        "hwfl_run_id" .= e.leHwflRunId,
        "payload" .= e.lePayload
      ]

newObserverBus :: IO ObserverBus
newObserverBus = ObserverBus <$> newTVarIO Map.empty

-- | Subscribe to live events for a run. Late subscribers do not replay history.
subscribe :: ObserverBus -> UUID -> IO (TChan LiveEvent)
subscribe (ObserverBus var) runId = atomically $ do
  m <- readTVar var
  case Map.lookup runId m of
    Just ch -> dupTChan ch
    Nothing -> do
      ch <- newBroadcastTChan
      writeTVar var (Map.insert runId ch m)
      dupTChan ch

publish :: ObserverBus -> LiveEvent -> IO ()
publish (ObserverBus var) ev = atomically $ do
  m <- readTVar var
  case Map.lookup ev.leRunId m of
    Just ch -> writeTChan ch ev
    Nothing -> do
      ch <- newBroadcastTChan
      writeTVar var (Map.insert ev.leRunId ch m)
      writeTChan ch ev

-- | Hwfl Observer that broadcasts onto the bus for @runId@.
busObserver :: ObserverBus -> UUID -> Text -> Observer
busObserver bus runId hwflRunId ev = do
  at <- getCurrentTime
  for_ (obsToLive at runId hwflRunId ev) (publish bus)

obsToLive :: UTCTime -> UUID -> Text -> ObsEvent -> Maybe LiveEvent
obsToLive at runId hwflRunId = \case
  ObsSpanOpen i ->
    Just $
      LiveEvent
        { leType = "span_open",
          leAt = at,
          leRunId = runId,
          leHwflRunId = hwflRunId,
          lePayload =
            object
              [ "id" .= i.soId,
                "parent_id" .= i.soParentId,
                "name" .= i.soName,
                "kind" .= spanKindText i.soKind,
                "attrs" .= i.soAttrs
              ]
        }
  ObsSpanClose i ->
    Just $
      LiveEvent
        { leType = "span_close",
          leAt = at,
          leRunId = runId,
          leHwflRunId = hwflRunId,
          lePayload =
            object
              [ "id" .= i.scId,
                "status" .= spanStatusText i.scStatus,
                "attrs" .= i.scAttrs,
                "snapshot_seq" .= i.scSnapshotSeq
              ]
        }
  ObsProgress msg ->
    Just $
      LiveEvent
        { leType = "progress",
          leAt = at,
          leRunId = runId,
          leHwflRunId = hwflRunId,
          lePayload = object ["message" .= msg]
        }
  ObsPaused i ->
    Just $
      LiveEvent
        { leType = "paused",
          leAt = at,
          leRunId = runId,
          leHwflRunId = i.piRunId,
          lePayload =
            object
              [ "status" .= i.piStatus,
                "message" .= i.piMessage,
                "confirm_title" .= i.piConfirmTitle,
                "confirm_detail" .= i.piConfirmDetail,
                "choice_options" .= i.piChoiceOptions
              ]
        }
  ObsFinished i ->
    Just $
      LiveEvent
        { leType = "finished",
          leAt = at,
          leRunId = runId,
          leHwflRunId = i.fiRunId,
          lePayload =
            object
              [ "status" .= i.fiStatus,
                "message" .= i.fiMessage
              ]
        }

encodeLiveEvent :: LiveEvent -> LBS.ByteString
encodeLiveEvent = encode

-- | One SSE frame (@data: …\\n\\n@).
formatSseFrame :: LiveEvent -> LBS.ByteString
formatSseFrame ev =
  "data: " <> encodeLiveEvent ev <> "\n\n"

heartbeatFrame :: UTCTime -> UUID -> Text -> LBS.ByteString
heartbeatFrame at runId hwflRunId =
  formatSseFrame
    LiveEvent
      { leType = "heartbeat",
        leAt = at,
        leRunId = runId,
        leHwflRunId = hwflRunId,
        lePayload = object []
      }
