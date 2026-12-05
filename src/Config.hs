-- src/Config.hs

{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RecordWildCards   #-}
{-# LANGUAGE DeriveGeneric     #-}
{-# LANGUAGE DeriveAnyClass    #-}
{-# LANGUAGE TypeApplications  #-}

module Config
  ( Config(..)
  , loadConfig
  ) where


import Data.Aeson
import Data.Either (isLeft)
import Control.Applicative ((<|>))
import Data.Text (Text, pack, unpack, strip)
import qualified Data.Text as T
import qualified Data.Text.IO as TIO
import Text.Read (readMaybe)
import Data.Maybe (fromMaybe, isNothing)
import Control.Monad (join, when)
import qualified Data.Map as Map
import Control.Exception (catch, IOException)
import Database.PostgreSQL.Simple (ConnectInfo (..), defaultConnectInfo)
import Data.Int (Int64, Int32)
import Text.Printf (printf)
import GHC.Generics (Generic)
import qualified Data.ByteString.Lazy.Char8 as LBS


instance ToJSON ConnectInfo
 

-- | A data type to hold all our application's configuration.
data Config = Config
  { configDBConnString           :: !Text
  , configApiPort                :: !Int
  , configConnInfo               :: !ConnectInfo
  , configFetchProxyUrl          :: !Text
  , configDadataKey              :: !Text
  , configDadataSecretKey        :: !Text
  } deriving (Generic, ToJSON)

type EnvMap = Map.Map Text Text

-- | Parses a single line from a .env file (e.g., "KEY=VALUE")
parseEnvLine :: Text -> Maybe (Text, Text)
parseEnvLine line =
  case T.breakOn "=" (strip line) of
    (key, val) | not (T.null val) -> Just (strip key, strip (T.drop 1 val))
    _                             -> Nothing

-- | Reads a .env file and parses it into a Map.
loadEnvFile :: FilePath -> IO EnvMap
loadEnvFile path = 
  ( Map.fromList 
  . mapMaybe parseEnvLine
  . T.lines <$> TIO.readFile path)
  `catch` handleIOError
  where
    mapMaybe :: (a -> Maybe b) -> [a] -> [b]
    mapMaybe _ [] = []
    mapMaybe f (x:xs) = case f x of
                          Just y  -> y : mapMaybe f xs
                          Nothing -> mapMaybe f xs
    handleIOError :: IOException -> IO EnvMap
    handleIOError _ = fmap (const Map.empty) $ putStrLn $ "Warning: .env file not found at " <> path <> ". Using defaults."

-- | Looks up a value in the EnvMap, returning a default if not found.
lookupWithDefault :: EnvMap -> Text -> Text -> Text
lookupWithDefault envMap key defValue = Map.findWithDefault defValue key envMap


-- | The main function to load all configuration.
loadConfig :: IO Config
loadConfig = do
  -- 1. Load the .env file into a Map
  env <- loadEnvFile ".env"

  -- 2. Look up each variable from the Map, providing defaults
  let dbHost = lookupWithDefault env "POSTGRES_HOST" "localhost"
  let dbPort = lookupWithDefault env "POSTGRES_PORT" "5432"
  let dbUser = lookupWithDefault env "POSTGRES_USER" "youruser"
  let dbPass = lookupWithDefault env "POSTGRES_PASSWORD" "yourpass"
  let dbName = lookupWithDefault env "POSTGRES_DB" "basket-min"
  let apiPortStr = lookupWithDefault env "API_INTERNAL_PORT" "8082"

  let configFetchProxyUrl = lookupWithDefault env "FETCH_PROXY_URL" "http://fetch-proxy:8080"
  let configDadataKey = lookupWithDefault env "DADATA_KEY" ""
  let configDadataSecretKey = lookupWithDefault env "DADATA_SECRET_KEY" ""
  -- 3. Convert the API port to an Int, with a fallback
  let configApiPort = fromMaybe 8082 (readMaybe (T.unpack apiPortStr) :: Maybe Int)


  -- 4. Construct the database connection string
  let configDBConnString =
        "host=" <> dbHost <>
        " port=" <> dbPort <>
        " user=" <> dbUser <>
        " password=" <> dbPass <>
        " dbname=" <> dbName

  let configConnInfo =
        defaultConnectInfo 
        { connectHost = T.unpack dbHost
        , connectPort = fromIntegral (read (T.unpack dbPort))
        , connectUser = T.unpack dbUser
        , connectPassword = T.unpack dbPass
        , connectDatabase = T.unpack dbName
        }

  -- 5. Return the final Config record
  pure $ Config {..}