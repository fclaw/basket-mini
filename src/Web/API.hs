-- We need these extensions for servant-generic
{-# LANGUAGE DataKinds            #-}
{-# LANGUAGE DeriveGeneric        #-}
{-# LANGUAGE TypeOperators        #-}
{-# LANGUAGE TemplateHaskell      #-}
{-# LANGUAGE TypeSynonymInstances #-}
{-# LANGUAGE FlexibleInstances    #-}
{-# LANGUAGE DeriveAnyClass       #-}
{-# LANGUAGE OverloadedStrings    #-}

module Web.API (Routes (..), basketMiniApiProxy, mkApiError) where

import GHC.Generics (Generic)
import Servant.API.Generic
import Data.Text (Text)
import Servant (Post, JSON, (:>), ReqBody)
import Data.Proxy (Proxy (..))
import Data.Int (Int64)
import Data.Aeson.TH
import Data.Aeson (ToJSON, FromJSON, toJSON, object, (.=))
import Data.Time (UTCTime)

import Location (Location)


-- | A standard structure for an error response.
data ApiError = ApiError
  { errorCode    :: Text -- A machine-readable error code, e.g., "product_not_found"
  , errorMessage :: Text -- A human-readable message
  } deriving (Show, Generic)

-- We can use the default Generic instances for ApiError
instance ToJSON ApiError
instance FromJSON ApiError


-- | The main response type that can be EITHER a success OR an error.
type ApiResponse a = Either ApiError a

-- | The Custom ToJSON instance. This is where the magic happens.
--   This tells Aeson how to convert our 'ApiResponse a' into JSON.
instance {-# OVERLAPPING #-} ToJSON a => ToJSON (ApiResponse a) where
  toJSON (Left apiError) =
    -- If it's an error, create an object like: {"ok": false, "error": {...}}
    object [ "ok"    .= False
           , "error" .= toJSON apiError
           ]
  toJSON (Right successData) =
    -- If it's a success, create an object like: {"ok": true, "ok": {...}}
    -- Wait, this is a typo. The key for successData should not be "ok". It should be something like "data".
    -- Let's correct it.
    object [ "ok"   .= True
           , "data" .= toJSON successData -- Let's use "data" for the payload
           ]


mkApiError :: Text -> ApiResponse a
mkApiError message = Left $ ApiError mempty message

-- This 'data' definition IS our new API ADT.
-- The 'route' parameter is a placeholder that Servant uses.
data Routes route = Routes
  {
    setLocation :: route :- "user" :> "location" :> ReqBody '[JSON] Location :> Post '[JSON] (ApiResponse ())
  } deriving (Generic)


basketMiniApiProxy :: Proxy (ToServantApi Routes)
basketMiniApiProxy = genericApi (Proxy :: Proxy Routes)