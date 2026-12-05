{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE TemplateHaskell #-}

module Web.Handlers where

import Katip
import Data.Proxy (Proxy (..))
import Data.Text (Text)
import qualified Data.Text as T
import Servant.API.Generic (ToServant)
import Servant.Server.Generic (AsServerT)
import Katip (logTM, Severity(..))
import Control.Monad.Reader (asks)
import Data.Traversable (for)
import Data.Maybe (fromMaybe)
import Data.Functor ((<&>))


import App (AppM, _appDBPool) -- Your custom monad
import Web.API (Routes(..)) -- Import the Routes data type


-- This is the implementation of our server.
-- It's a record of handlers that matches the 'Routes' data type.
apiHandlers :: Routes (AsServerT AppM)
apiHandlers = 
  Routes 
  { 
    getTest = pure "Hello, World!"
  }
