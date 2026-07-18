-- | Phase A bearer authentication.
module HwflServer.Auth
  ( AuthError (..),
    requireBearer,
  )
where

import Data.Text (Text)
import Data.Text qualified as T

data AuthError
  = AuthMissing
  | AuthInvalid
  deriving stock (Eq, Show)

-- | Validate @Authorization: Bearer <token>@ against the configured secret.
requireBearer :: Text -> Maybe Text -> Either AuthError ()
requireBearer expected = \case
  Nothing -> Left AuthMissing
  Just header ->
    case T.stripPrefix "Bearer " header of
      Just token | T.strip token == expected -> Right ()
      _ -> Left AuthInvalid
