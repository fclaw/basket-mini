-- We need TemplateHaskell to generate functions from SQL files
{-# LANGUAGE TemplateHaskell       #-}
-- Also helpful for writing the TH splices
{-# LANGUAGE QuasiQuotes           #-}
{-# LANGUAGE OverloadedStrings     #-}
{-# LANGUAGE TypeApplications      #-}
{-# LANGUAGE DataKinds             #-}
{-# LANGUAGE TupleSections         #-}
{-# LANGUAGE ScopedTypeVariables   #-}
{-# LANGUAGE RecordWildCards       #-}


module DB () where

import Data.Tuple.Ops
import Data.Int (Int64)
import qualified Hasql.TH as Hasql
import qualified Hasql.Pool as Hasql
import qualified Hasql.Transaction as Hasql
import qualified Hasql.Transaction.Sessions as Hasql
import qualified Hasql.Statement as Hasql
import Control.Monad.IO.Class (liftIO, MonadIO)
import Data.Profunctor (dimap, lmap, rmap)
import Data.Text (pack, Text)
import Data.Aeson (toJSON, fromJSON, FromJSON, Value, Result(..))
import Data.Time (UTCTime)
import qualified Data.Vector as V

import App (AppM)
import TH.Record (recordToTuple)

tshow :: Show a => a -> Text
tshow = pack . show

runTransactionM :: MonadIO m => Hasql.Pool -> Hasql.Mode -> Hasql.Transaction a -> m (Either Hasql.UsageError a)
runTransactionM pool mode = liftIO . Hasql.use pool . Hasql.transaction Hasql.Serializable mode
{-# INLINE runTransactionM #-}
