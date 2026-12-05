{-# LANGUAGE DeriveGeneric       #-}
{-# LANGUAGE FlexibleContexts    #-}
{-# LANGUAGE OverloadedStrings   #-}
{-# LANGUAGE RecordWildCards     #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TemplateHaskell     #-}
{-# LANGUAGE DeriveAnyClass      #-}

module Location
  ( Location(..)
  , Coordinates(..)
  , StoreCluster(..)
  , ResolvedLocation(..)
  , resolveUserLocation
  ) where

import           Control.Monad.Catch    (MonadCatch)
import           Control.Monad.IO.Class (MonadIO)
import           Data.Aeson             (FromJSON (..), ToJSON (..), object, withObject, (.:), (.=), (.:?))
import           Data.Int               (Int64)
import           Data.Maybe             (listToMaybe)
import           Data.Text              (Text)
import qualified Data.Text              as T
import           GHC.Generics           (Generic)
import           Http                   (HttpError, QueryParams, Token (..), getReq, postReq)
import           Katip                  (KatipContext, Severity (..), logStr, logTM)
import           Network.HTTP.Client    (Manager)
import           Text.Read              (readMaybe)
import           Control.Monad.Reader   (asks)


import App (AppM, _configFetchProxyUrl, _configHttpManager, _configDadataKey, _configDadataSecretKey)

-- | Input ADT received from Python bot on POST /user/location
data Location = Location
  { locationUserId :: Int64
  , locationCity   :: Text
  , locationStreet :: Text
  , locationHouse  :: Text
  } deriving (Generic, Show, ToJSON, FromJSON)

-- | Intermediate geocoded coordinates
data Coordinates = Coordinates
  { lat :: Double
  , lon :: Double
  } deriving (Eq, Show, Generic, ToJSON, FromJSON)

-- | Resolved X5 store SAP IDs for the user's neighborhood
data StoreCluster = StoreCluster
  { perekrestokId :: Maybe Text
  , pyaterochkaId :: Maybe Text
  , chizhikId     :: Maybe Text
  } deriving (Eq, Ord, Show, Generic, ToJSON, FromJSON)

-- | Final output ADT returned to Python bot
data ResolvedLocation = ResolvedLocation
  { locationLabel :: Text
  , coords        :: Coordinates
  , cluster       :: StoreCluster
  } deriving (Eq, Show, Generic, ToJSON, FromJSON)

-- | Top-level 2-phase location resolver using your Http module
resolveUserLocation :: Location -> AppM (Either Text ResolvedLocation)
resolveUserLocation loc = do
  $(logTM) InfoS $ logStr ("Resolving location for user: " <> show (locationUserId loc))

  mgr <- asks _configHttpManager
  dadataKey <- asks _configDadataKey
  secretKey <- asks _configDadataSecretKey
  proxyBaseUrl <- asks _configFetchProxyUrl 

  -- PHASE 1: Geocode (city, street, house) -> (cleanLabel, Coordinates)
  eGeo <- geocodeAddress mgr dadataKey secretKey loc
  case eGeo of
    Left err -> do
      $(logTM) WarningS $ logStr ("Phase 1 geocoding failed: " <> err)
      pure (Left err)

    Right (cleanLabel, point) -> do
      $(logTM) InfoS $ logStr ("Phase 1 geocoding succeeded: " <> cleanLabel <> " at " <> T.pack (show point))
      -- PHASE 2: Query retailers in turn via fetch-proxy
      perekId <- fetchNearestStore mgr proxyBaseUrl "perekrestok" point
      tc5Id   <- fetchNearestStore mgr proxyBaseUrl "tc5" point
      chizhId <- fetchNearestStore mgr proxyBaseUrl "chizhik" point

      let storeCluster = StoreCluster
            { perekrestokId = perekId
            , pyaterochkaId = tc5Id
            , chizhikId     = chizhId
            }

      pure $ Right ResolvedLocation
        { locationLabel = cleanLabel
        , coords        = point
        , cluster       = storeCluster
        }

--------------------------------------------------------------------------------
-- PHASE 1: DaData Address -> Coordinates
--------------------------------------------------------------------------------

-- | DaData Clean Address response item
data DaDataCleanResult = DaDataCleanResult
  { result :: Text
  , geoLat :: Maybe Text
  , geoLon :: Maybe Text
  } deriving (Show)

instance FromJSON DaDataCleanResult where
  parseJSON = withObject "DaDataCleanResult" $ \v -> do
    res  <- v .: "result"
    glat <- v .:? "geo_lat"
    glon <- v .:? "geo_lon"
    pure $ DaDataCleanResult res glat glon

-- | Fixed Phase 1: DaData POST https://dadata.ru
geocodeAddress
  :: Manager
  -> Text       -- ^ DaData API key
  -> Text       -- ^ DaData Secret key (X-Secret)
  -> Location
  -> AppM (Either Text (Text, Coordinates))
geocodeAddress mgr apiKey secretKey Location{..} = do
  let rawQuery = T.intercalate " " [locationCity, locationStreet, locationHouse]
      reqBody  = [rawQuery] :: [Text]
      token    = Just $ Token "Authorization" ("Token " <> apiKey)
      headers  = [ ("X-Secret", secretKey)
                 , ("Accept", "application/json")
                 ]
      url      = "https://cleaner.dadata.ru/api/v1/clean/address"

  eResp :: Either HttpError [DaDataCleanResult] <- postReq mgr url reqBody headers token
  case eResp of
    Left httpErr ->
      pure $ Left ("DaData clean request failed: " <> T.pack (show httpErr))
    Right items ->
      case listToMaybe items of
        Nothing ->
          pure $ Left "Address not found in DaData"
        Just DaDataCleanResult{..} ->
          case (geoLat >>= readMaybe . T.unpack, geoLon >>= readMaybe . T.unpack) of
            (Just la, Just lo) -> pure $ Right (result, Coordinates la lo)
            _                  -> pure $ Left "Address cleaned, but missing coordinates"


--------------------------------------------------------------------------------
-- PHASE 2: Sequential Store Lookup via fetch-proxy
--------------------------------------------------------------------------------

newtype StoreLookupResp = StoreLookupResp
  { storeId :: Maybe Text
  } deriving (Show, Generic)

instance FromJSON StoreLookupResp

fetchNearestStore
  :: (KatipContext m, MonadIO m, MonadCatch m)
  => Manager
  -> Text
  -> Text
  -> Coordinates
  -> m (Maybe Text)
fetchNearestStore mgr proxyBaseUrl retailer Coordinates{..} = do
  let url = T.unpack proxyBaseUrl <> "/v1/nearest-store"
      qParams :: QueryParams
      qParams =
        [ ("retailer", retailer)
        , ("lat",      T.pack (show lat))
        , ("lon",      T.pack (show lon))
        ]

  eResp :: Either HttpError StoreLookupResp <- getReq mgr url qParams [] Nothing
  case eResp of
    Left err -> do
      $(logTM) WarningS $ logStr ("Store lookup failed for " <> retailer <> ": " <> T.pack (show err))
      pure Nothing
    Right StoreLookupResp{..} ->
      pure storeId
