-- We need these extensions for servant-generic
{-# LANGUAGE DataKinds         #-}
{-# LANGUAGE DeriveGeneric     #-}
{-# LANGUAGE TypeOperators     #-}
{-# LANGUAGE TemplateHaskell            #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}

module Web.API (Routes (..), basketMiniApiProxy) where

import GHC.Generics (Generic)
import Servant.API.Generic
import Data.Text (Text)
import Servant (Get, Post, JSON, (:>), Capture, QueryParam)
import Data.Proxy (Proxy (..))
import Data.Int (Int64)
import Data.Aeson.TH
import Data.Time (UTCTime)

-- This 'data' definition IS our new API ADT.
-- The 'route' parameter is a placeholder that Servant uses.
data Routes route = Routes
  {
    -- Example endpoint: GET /fabric-listing
   getTest :: route :- "test" :> Get '[JSON] Text
  } deriving (Generic)


basketMiniApiProxy :: Proxy (ToServantApi Routes)
basketMiniApiProxy = genericApi (Proxy :: Proxy Routes)